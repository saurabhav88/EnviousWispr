import CoreAudio
import EnviousWisprAppKitTestSupport
import EnviousWisprNoteApps
import Foundation
import Testing
import os

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprCore
@testable import EnviousWisprLLM
@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing
@testable import EnviousWisprServices
@testable import EnviousWisprStorage

/// #3972 C4a: when these fail, a meeting loads a model the delivery code is replacing, keeps a
/// model locked after it finished or failed, or History's delete of a meeting leaves its audio.
@MainActor
@Suite("Meeting wiring", .tags(.productOutcome, .localParallel), .timeLimit(.minutes(1)))
struct MeetingWiringTests {

  // MARK: - Model claim

  static func selection(_ name: String, revision: String? = "r1") -> ParakeetModelSelection {
    ParakeetModelSelection(
      model: .ultra, revision: revision,
      directory: URL(fileURLWithPath: "/tmp/meeting-wiring-\(name)", isDirectory: true),
      cacheOnly: true, displayBytes: 1, repairable: false, generation: 0)
  }

  static func key(_ selection: ParakeetModelSelection) -> String {
    MeetingModelUseGate.key(forInstallDirectory: selection.directory)
  }

  @MainActor
  final class Resolver {
    var answers: [ParakeetModelSelection?]
    private(set) var calls = 0
    init(_ answers: [ParakeetModelSelection?]) { self.answers = answers }
    func next() -> ParakeetModelSelection? {
      calls += 1
      return answers.count > 1 ? answers.removeFirst() : answers.first ?? nil
    }
  }

  @Test("a claim holds the install it re-resolved under the gate, and releases it")
  func claimHoldsAndReleases() async throws {
    let gate = MeetingModelUseGate()
    let a = Self.selection("a")
    let resolver = Resolver([a])
    let claim = MeetingModelClaim(gate: gate, resolve: { resolver.next() })
    try await claim.acquire()
    #expect(resolver.calls == 2)
    #expect(claim.selection == a)
    #expect(claim.engineIdentity == "ultra:r1")
    #expect(await gate.isInUse(Self.key(a)))
    await claim.release()
    #expect(await gate.isInUse(Self.key(a)) == false)
    await claim.release()
  }

  @Test("a selection that changes while waiting for the gate is released and resolved again")
  func changedSelectionRetries() async throws {
    let gate = MeetingModelUseGate()
    let a = Self.selection("a")
    let b = Self.selection("b")
    // First pass: a, then b under the gate. Second pass: b both times.
    let resolver = Resolver([a, b, b, b])
    let claim = MeetingModelClaim(gate: gate, resolve: { resolver.next() })
    try await claim.acquire()
    #expect(claim.selection == b)
    #expect(await gate.isInUse(Self.key(a)) == false)
    #expect(await gate.isInUse(Self.key(b)))
    await claim.release()
  }

  @Test("no model, a model gone under the gate, or one that never settles: nothing stays held")
  func failuresHoldNothing() async {
    let gate = MeetingModelUseGate()
    let none = MeetingModelClaim(gate: gate, resolve: { nil })
    await #expect(throws: MeetingWiringError.noInstalledModel) { try await none.acquire() }

    let a = Self.selection("a")
    let vanishing = Resolver([a, nil])
    let gone = MeetingModelClaim(gate: gate, resolve: { vanishing.next() })
    await #expect(throws: MeetingWiringError.noInstalledModel) { try await gone.acquire() }
    #expect(await gate.isInUse(Self.key(a)) == false)

    let b = Self.selection("b")
    let flapping = Resolver([a, b, a, b, a, b])
    let unstable = MeetingModelClaim(gate: gate, resolve: { flapping.next() })
    await #expect(throws: MeetingWiringError.selectionUnstable) { try await unstable.acquire() }
    #expect(await gate.isInUse(Self.key(a)) == false)
    #expect(await gate.isInUse(Self.key(b)) == false)
    #expect(unstable.selection == nil)
  }

  @Test("cancelled while an install change holds the gate: throws and holds nothing")
  func cancelWhileWaitingForGate() async throws {
    let gate = MeetingModelUseGate()
    let a = Self.selection("a")
    try await gate.beginMutation(Self.key(a))
    let claim = MeetingModelClaim(gate: gate, resolve: { a })
    let acquiring = Task { @MainActor in try await claim.acquire() }
    // Whether the cancel lands before or while the use waits, the claim must throw and hold
    // nothing (the gate checks cancellation at entry and after each wake).
    acquiring.cancel()
    await #expect(throws: CancellationError.self) { try await acquiring.value }
    await gate.endMutation(Self.key(a))
    #expect(await gate.isInUse(Self.key(a)) == false)
    #expect(claim.selection == nil)
  }

  @Test("an unknown revision gives no checkpoint identity, so its pieces are never reused")
  func unknownRevisionHasNoIdentity() async throws {
    let gate = MeetingModelUseGate()
    let unnamed = Self.selection("u", revision: nil)
    let claim = MeetingModelClaim(gate: gate, resolve: { unnamed })
    try await claim.acquire()
    #expect(claim.engineIdentity == nil)
    await claim.release()
  }

  // MARK: - The real factory

  @Test("the production job factory forwards the optional route, frozen evidence and saved name")
  func realFactoryUsesNeuralSelection() async throws {
    let rig = try Rig()
    rig.dictation.backend = .parakeet
    rig.dictation.hears = true
    rig.dictation.published = Self.selection("neural-\(UUID().uuidString)")
    let calls = OSAllocatedUnfairLock(initialState: [String]())
    rig.inputs.analyzeSpeakers = { _ in
      calls.withLock { $0.append("legacy") }
      return MeetingNeuralSpeakerTestData.analysis(2)
    }
    var snapshots = 0
    rig.inputs.neuralSpeakersAvailable = {
      snapshots += 1
      return true
    }
    rig.inputs.analyzeNeuralSpeakers = { request in
      calls.withLock { $0.append(request.preset == .offline ? "offline" : "low") }
      #expect(await request.canContinue())
      return MeetingNeuralSpeakerTestData.analysis(
        1, stray: request.preset == .offline ? 1_000 : nil)
    }
    let folder = try MeetingAudioFixture.folder("neural-wiring")
    let url = try MeetingAudioFixture.writeSegment(
      in: folder, track: .callSound, index: 1, startMs: 0, frames: 480_000)
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let result = try await job.runTestAttempt(
      tracks: [.callSound: MeetingTrackAudio(files: [(url, 0)])], language: nil,
      callSpeakers: .usable(MeetingNeuralSpeakerTestData.pairLog())
    ) { _ in }
    #expect(calls.withLock { $0 } == ["legacy", "offline", "low"])
    #expect(snapshots == 1)
    #expect(result.naming?.result.proposals == ["sys:N0": "Alex Rivera"])
    #expect(result.composition.text.split(whereSeparator: \.isWhitespace).count == 30)
    #expect(
      rig.lineBox.lines.contains {
        $0.contains("MEETING_SPEAKER_SELECTION route=offline reason=selected")
          && $0.contains("offline_count=2 low_count=1")
          && $0.hasSuffix(" offline_counted=1 low_counted=1")
      })
    #expect(!rig.lease.isBusy)
  }

  @MainActor
  final class SilentVolume: OutputVolumeControlling {
    func identity(of device: AudioDeviceID) -> OutputDeviceIdentity? { nil }
    func device(forUID uid: String) -> AudioDeviceID? { nil }
    func readVolume(of device: AudioDeviceID) -> OutputPropertyRead<Float> { .unsupported }
    func readMute(of device: AudioDeviceID) -> OutputPropertyRead<Bool> { .unsupported }
    func setVolume(_ volume: Float, of device: AudioDeviceID) -> Bool { false }
    func setMute(_ muted: Bool, of device: AudioDeviceID) -> Bool { false }
    func restore(
      _ request: OutputRestoreRequest,
      completion: @escaping @MainActor @Sendable (OutputRestoreResult) -> Void
    ) {
      completion(
        OutputRestoreResult(
          volume: request.volume, mute: request.mute, foundDevice: false,
          wasAbandoned: request.phase.wasAbandoned, confirmedRestored: false))
    }
  }

  @MainActor
  final class SilentMedia: MediaPlaybackControlling {
    func pause(holdID: UUID, completion: @escaping @MainActor (MediaPauseOutcome) -> Void) {
      completion(.nothingPlaying)
    }
    func resume(holdID: UUID, completion: @escaping @MainActor (MediaResumeOutcome) -> Void) {
      completion(.nothingToResume)
    }
    func resumeOrphan(
      holdID: UUID, targets: [String],
      completion: @escaping @MainActor (MediaResumeOutcome) -> Void
    ) { completion(.nothingToResume) }
    func preflightConsent(completion: @escaping @MainActor (Bool) -> Void) { completion(true) }
  }

  @MainActor
  final class NoTelemetry: OtherAudioTelemetrySink {
    func recordKnownFacts(_ summary: OtherAudioTakeSummary) {}
    func recordTakeSummary(_ summary: OtherAudioTakeSummary) {}
    func recordMediaSettled(
      _ media: OtherAudioMediaDisposition, holdID: UUID, failure: String?, route: String?,
      adapterFailure: String?
    ) {}
    func breadcrumb(_ message: String, data: [String: String]) {}
    func captureDefect(_ message: String, data: [String: String]) {}
  }

  @MainActor
  final class Rig {
    let root: URL
    let store: MeetingStore
    let transcripts: TranscriptCoordinator
    let gate = MeetingModelUseGate()
    var selection: ParakeetModelSelection?
    var workChanges = 0
    var inputs: MeetingWiring.Inputs
    let lease: EngineLease
    let dictation: DictationSide
    let wakes: MeetingWakeSignal
    /// What macOS answers about the calendar.
    let calendarAccess: OSAllocatedUnfairLock<CalendarAccess.Status>

    init() throws {
      root = TestTemporaryDirectory.url
        .appendingPathComponent("MeetingWiringTests-\(UUID().uuidString)", isDirectory: true)
      store = MeetingStore(root: root)
      try store.prepareRoot()
      transcripts = TranscriptCoordinator(
        store: TranscriptStore(directory: root.appendingPathComponent("history")))
      let hold = OtherAudioHold(
        dependencies: OtherAudioHold.Dependencies(
          effects: OtherAudioEffects(volume: SilentVolume(), media: SilentMedia()),
          defaultOutputDeviceID: { nil },
          store: OtherAudioHoldStore(directory: root.appendingPathComponent("hold")),
          telemetry: NoTelemetry(), log: { _ in }, nowMicros: { 0 }, sleep: { _ in }, pid: 1,
          isProcessAlive: { _ in false }))
      let box = SelectionBox()
      selectionBox = box
      let changes = ChangeCounter()
      changeCounter = changes
      let dictation = DictationSide()
      self.dictation = dictation
      let lease = EngineLease()
      self.lease = lease
      let wakes = MeetingWakeSignal()
      self.wakes = wakes
      // As production wires them (`WisprBootstrapper`): a release, and a withdrawn dictation
      // reservation, wake a meeting operation waiting for the engine.
      lease.onReleased = { wakes.poke() }
      lease.onReservationWithdrawn = { wakes.poke() }
      let logBox = LineBox()
      lineBox = logBox
      let pressure = MeetingMemoryPressure()
      self.pressure = pressure
      let ownBackends = OwnBackendFactory()
      self.ownBackends = ownBackends
      let speakers = SpeakerSpy()
      speakers.lease = lease
      self.speakers = speakers
      let calendarAccess = OSAllocatedUnfairLock(initialState: CalendarAccess.Status.notAsked)
      self.calendarAccess = calendarAccess
      inputs = MeetingWiring.Inputs(
        store: store,
        settings: SettingsManager(defaults: TestDefaults.suite("ew-meeting-\(UUID().uuidString)")!),
        permissions: PermissionsService(
          microphoneReader: { .authorized },
          calendarReader: { calendarAccess.withLock { $0 } },
          flagStore: TestDefaults.permissionFlags()),
        otherAudioHold: hold, transcriptCoordinator: transcripts,
        isDictationIdle: { true }, dictationWakes: wakes,
        sharedEngine: MeetingWiring.SharedEngine(
          admission: .live(lease: lease, as: .meeting),
          isSwitchSettled: { dictation.switchSettled }, activeBackend: { dictation.backend },
          ensureReady: {
            dictation.readyCalls += 1
            return .ready
          },
          isModelLoaded: { true }, isLoadOrUnloadInFlight: { false },
          publishedSelection: { dictation.published },
          transcribe: { samples, _ in
            dictation.decodes.append((samples.count, lease.currentHolder))
            await dictation.onDecode?()
            guard dictation.hears else { throw DictationSide.Undecodable() }
            return DictationSide.heard(samples)
          },
          disarmEngineTimers: { dictation.disarms += 1 },
          rearmEngineTimers: { dictation.rearms += 1 },
          recoveryRecheck: { dictation.rechecks += 1 }),
        memoryPressure: pressure,
        offlineModeAdmission: ASRManager(
          engineMutationScope: .alwaysAllowedForTesting,
          parakeetSelection: ParakeetSelectionProvider()),
        meetingSelection: { box.selection },
        parakeet: .init(installed: { true }, installedNow: { true }), modelUseGate: gate,
        isDeliveryEnabled: { true },
        workChanged: { changes.count += 1 }, log: { logBox.append($0) },
        // An isolated key folder: never the real Keychain or key files.
        keychain: KeychainManager(
          backend: .legacyFiles,
          legacyStore: FileLegacyKeyStore(
            storageDirectory: root.appendingPathComponent("keys"))),
        cloudModelList: { nil },
        noteApps: NoteAppsModel(
          store: NoteAppsStore(directory: root.appendingPathComponent("noteApps"))),
        emitNoteSent: { _ in },
        makeMeetingBackend: { [ownBackends] in ownBackends.make() },
        analyzeSpeakers: { [speakers] audio in await speakers.analyze(audio) })
    }

    /// History lists through the catalog, as the app wires it (#4586).
    func attachCatalog() -> HistoryCatalogRig {
      let changes = HistorySourceChanges()
      let historyStore = TranscriptStore(
        directory: root.appendingPathComponent("history"), historyChanges: changes)
      let catalogRoot = TestTemporaryDirectory.url.appendingPathComponent(
        "MeetingWiringTests-catalog-\(UUID().uuidString)", isDirectory: true)
      let session = HistoryCatalogSession(
        changes: changes, sources: historyStore.historyCatalogSources(meetings: store),
        directory: catalogRoot)
      transcripts.catalogSession = session
      return HistoryCatalogRig(
        root: catalogRoot, changes: changes, store: historyStore, meetings: store,
        session: session, coordinator: transcripts)
    }

    /// The meeting's own backend factory, counted; its backends park in prepare on request.
    let ownBackends: OwnBackendFactory
    let speakers: SpeakerSpy

    let selectionBox: SelectionBox
    let changeCounter: ChangeCounter
    let lineBox: LineBox
    let pressure: MeetingMemoryPressure
  }

  /// Dictation's side of the shared engine, faked at `MeetingWiring.SharedEngine`. Whisper by
  /// default, so the final pass keeps the meeting's own engine unless a test says Parakeet.
  @MainActor
  final class DictationSide {
    struct Undecodable: Error {}
    var backend: ASRBackendType = .whisper
    /// False while an engine switch is pending (the picked engine is not the running one yet).
    var switchSettled = true
    var published: ParakeetModelSelection?
    var readyCalls = 0
    var decodes: [(samples: Int, holder: SharedEngineHolder?)] = []
    var disarms = 0
    var rearms = 0
    var rechecks = 0
    /// Runs inside each decode, while the meeting holds the lease.
    var onDecode: (@MainActor () async -> Void)?
    /// When true a decode returns words: one timed word per whole second of audio.
    var hears = false

    nonisolated static func heard(_ samples: [Float]) -> ASRResult {
      let seconds = samples.count / 16_000
      var text = ""
      var timings: [ASRWordTiming] = []
      for second in 0..<seconds {
        if !text.isEmpty { text += " " }
        let lower = text.utf16.count
        text += "word\(second)"
        timings.append(
          ASRWordTiming(
            word: "word\(second)", range: lower..<text.utf16.count, startMs: second * 1_000,
            endMs: second * 1_000 + 400))
      }
      return ASRResult(
        text: text, language: nil, duration: Double(seconds), processingTime: 0,
        backendType: .parakeet, wordTimings: timings)
    }
  }

  /// Counts the meeting's own backend constructions. Builds the real `ParakeetBackend` (so a
  /// missing install fails to load, as in production) unless a test asks for `backend`, one fake
  /// it holds, which can park in prepare.
  final class OwnBackendFactory: Sendable {
    let made = OSAllocatedUnfairLock(initialState: 0)
    let usesFake = OSAllocatedUnfairLock(initialState: false)
    let backend = FakeMeetingBackend()
    func make() -> any MeetingSpeechBackend {
      made.withLock { $0 += 1 }
      return usesFake.withLock { $0 } ? backend : ParakeetBackend()
    }
  }

  actor FakeMeetingBackend: MeetingSpeechBackend {
    private var parks = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var parkWatchers: [CheckedContinuation<Bool, Never>] = []
    /// From now on, prepare parks until `releasePrepare()`.
    func parkPrepares() { parks = true }
    func prepareMeeting(selection: ParakeetModelSelection) async throws {
      guard parks else { return }
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        parked.append(c)
        parkWatchers.forEach { $0.resume(returning: true) }
        parkWatchers.removeAll()
      }
    }
    /// True once prepare is parked; false after 5 s.
    func waitForParkedPrepare() async -> Bool {
      if !parked.isEmpty { return true }
      return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
        parkWatchers.append(c)
        Task {
          try? await Task.sleep(for: .seconds(5))  // deadline-fallback: bounds the signal wait
          await self.expireWatchers()
        }
      }
    }
    private func expireWatchers() {
      parkWatchers.forEach { $0.resume(returning: false) }
      parkWatchers.removeAll()
    }
    func releasePrepare() {
      parked.forEach { $0.resume() }
      parked.removeAll()
    }
    func transcribeMeeting(samples: [Float], language: String?) async throws -> ASRResult {
      DictationSide.heard(samples)
    }
    func transcribeFile(
      samples: [Float], language: String?, onProgress: (@Sendable (Double) -> Void)?,
      onInferenceEntered: ASRInferenceEntryObserver?
    ) async throws -> EnviousWisprCore.ASRResult {
      try await transcribeMeeting(samples: samples, language: language)
    }
    func unload() async {}
  }

  /// Speaker analysis, recorded: whether the engine lease was free when it started.
  @MainActor
  final class SpeakerSpy {
    var calls = 0
    var leaseBusyAtStart: [Bool] = []
    var lease: EngineLease?
    func analyze(_ audio: MeetingTrackAudio) async -> MeetingSpeakerAnalysis {
      calls += 1
      leaseBusyAtStart.append(lease?.isBusy ?? false)
      return MeetingSpeakerAnalysis(outcome: .single, segments: [])
    }
  }

  @MainActor
  final class LineBox {
    private(set) var lines: [String] = []
    private var watchers:
      [(text: String, count: Int, continuation: CheckedContinuation<Bool, Never>)] = []

    func append(_ line: String) {
      lines.append(line)
      let met:
        ((text: String, count: Int, continuation: CheckedContinuation<Bool, Never>)) -> Bool = {
          [lines] watcher in lines.filter { $0.contains(watcher.text) }.count >= watcher.count
        }
      let hit = watchers.filter(met)
      watchers.removeAll(where: met)
      hit.forEach { $0.continuation.resume(returning: true) }
    }

    /// True once `count` lines containing `text` have been logged (now or later); false after 5 s.
    func waitForLine(containing text: String, count: Int = 1) async -> Bool {
      if lines.filter({ $0.contains(text) }).count >= count { return true }
      return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
        watchers.append((text, count, c))
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(5))  // deadline-fallback: bounds the signal wait
          guard let self else { return }
          let expired = self.watchers.filter { $0.text == text }
          self.watchers.removeAll { $0.text == text }
          expired.forEach { $0.continuation.resume(returning: false) }
        }
      }
    }
  }

  @MainActor
  final class SelectionBox {
    var selection: ParakeetModelSelection?
  }

  @MainActor
  final class ChangeCounter {
    var count = 0
  }

  /// #4443: EG-1 is retired from summaries; choosing `.egOne` fails closed with `.notForSummaries`,
  /// while `.egM` passes configuration readiness.
  @Test("wired summaries refuse retired EG-1 and accept EG-M without touching dictation")
  func egmSummaryRetiresEGOneAndAcceptsEGM() throws {
    var rig = try Rig()
    rig.inputs.summaryPhysicalMemoryBytes = { 16 * (1 << 30) }
    let settings = rig.inputs.settings
    let coordinator = MeetingWiring.make(rig.inputs)
    let summaries = try #require(coordinator.summaries)

    settings.llmProvider = .egOne
    settings.meetingSummaryLLMProvider = .egOne
    #expect(summaries.configurationProblem() == .notForSummaries)

    settings.meetingSummaryLLMProvider = .egM
    #expect(summaries.configurationProblem() == nil)

    var lowMemRig = try Rig()
    lowMemRig.inputs.summaryPhysicalMemoryBytes = { 8 * (1 << 30) }
    lowMemRig.inputs.settings.meetingSummaryLLMProvider = .egM
    let lowMemSummaries = try #require(MeetingWiring.make(lowMemRig.inputs).summaries)
    #expect(lowMemSummaries.configurationProblem() == .notForSummaries)
  }

  /// #4287: the production summary owner reads the Summaries tab's engine, not dictation's.
  @Test("the wired summary owner uses the summary engine, never dictation's")
  func summariesUseTheirOwnEngine() throws {
    let rig = try Rig()
    let settings = rig.inputs.settings
    let coordinator = MeetingWiring.make(rig.inputs)
    let summaries = try #require(coordinator.summaries)

    settings.llmProvider = .egOne
    settings.meetingSummaryLLMProvider = .claude
    // #4353 D2: no model is preselected, so the empty choice is the summary's own problem.
    #expect(summaries.configurationProblem() == .cloudNoModel(.claude))
    settings.meetingSummaryLLMModel = "claude-haiku-4-5"
    #expect(summaries.configurationProblem() == nil, "dictation's EG-1 must not block summaries")

    settings.llmProvider = .claude
    settings.meetingSummaryLLMProvider = .s1Mini
    #expect(summaries.configurationProblem() == .notForSummaries)

    settings.meetingSummaryLLMProvider = LLMProvider.none
    #expect(summaries.configurationProblem() == .noProvider)
  }

  @Test("History's delete of a meeting row goes through EnviousMeet and removes its folder")
  func historyDeleteRoutesThroughMeetings() async throws {
    let rig = try Rig()
    let coordinator = MeetingWiring.make(rig.inputs)
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try rig.store.create(record)
    record.state = .ready
    try rig.store.save(record)
    coordinator.launch()
    let row = Transcript(
      id: record.transcriptID, text: "standup", backendType: .parakeet, meetingID: record.id)
    try await rig.transcripts.saveAndShowDurably(row)

    await rig.transcripts.delete(row)
    await MeetingCoordinatorTests.eventually("meeting gone") {
      coordinator.meetings.isEmpty && !rig.transcripts.hasRow(id: row.id)
    }
    #expect(FileManager.default.fileExists(atPath: rig.store.folder(for: record.id).path) == false)
  }

  @Test(
    "#4286: after a relaunch, an invited-only search matches and the launch read loads the invited people"
  )
  func relaunchInvitedSearch() async throws {
    let rig = try Rig()
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try rig.store.create(record)
    record.state = .ready
    try rig.store.save(record)
    try rig.store.appendFacts(
      [
        AttendeeFact(
          name: "Dana Lee", email: "dana@acme.com", role: .required, status: .accepted,
          isSelf: false, isOrganizer: true
        ).fact(source: MeetingFact.eventKitSource, capturedAt: record.createdAt)
      ], meeting: record.id)
    let row = Transcript(
      id: record.transcriptID, text: "standup", backendType: .parakeet, meetingID: record.id)
    try await rig.transcripts.saveAndShowDurably(row)

    // It indexes the meeting folder's facts when it starts, with no launch read involved.
    let history = rig.attachCatalog()
    defer { history.remove() }

    let coordinator = MeetingWiring.make(rig.inputs)
    coordinator.launch()
    rig.transcripts.startHistoryCatalog()
    await history.session.waitForIndexingForTesting()
    rig.transcripts.browser.setHistoryQuery("acme.com", in: .meetings)
    #expect(await history.listedRowIDs(.meetings) == [row.id])
    await MeetingCoordinatorTests.eventually("invited people loaded by the launch read") {
      coordinator.documents.invitedSearchTerms(record.id).contains("acme.com")
    }
  }

  @Test("a meeting delete from History that cannot finish shows History's failure message (#4079)")
  func historyMeetingDeleteFailureIsShown() async throws {
    let rig = try Rig()
    let coordinator = MeetingWiring.make(rig.inputs)
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try rig.store.create(record)
    record.state = .ready
    try rig.store.save(record)
    coordinator.launch()
    let row = Transcript(
      id: record.transcriptID, text: "standup", backendType: .parakeet, meetingID: record.id)
    try await rig.transcripts.saveAndShowDurably(row)

    // A read-only History folder: the meeting's row file cannot be removed.
    let history = rig.root.appendingPathComponent("history")
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: history.path)
    defer {
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: history.path)
    }
    await rig.transcripts.delete(row)
    await MeetingCoordinatorTests.eventually("failure shown") {
      rig.transcripts.actionFailure == .delete
    }
    #expect(rig.transcripts.hasRow(id: row.id))
  }

  /// #5652: when this fails, a finished meeting cannot be sent to Obsidian, a note that a quit cut
  /// short never arrives, the note differs from the meeting's page, its name is in the log, the
  /// page does not notice a speaker's new name, or deleting the meeting deletes the note.
  @Test(
    "a finished meeting goes to an Obsidian vault, and its note stays when it is deleted",
    arguments: [false, true])
  func noteToObsidian(cutShortByQuit: Bool) async throws {
    let rig = try Rig()
    let vault = rig.root.appendingPathComponent("Vault", isDirectory: true)
    for folder in [".obsidian", "Clients"] {
      try FileManager.default.createDirectory(
        at: vault.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    let place = NotePlace.obsidian(vaultPath: vault.path, bookmark: nil, folder: "Clients")
    rig.inputs.noteApps.save {
      $0[.obsidian] = .init(isOn: true, parts: NoteParts(transcript: true), meetings: place)
    }
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    record.title = "Pricing review"
    try rig.store.create(record)
    record.state = .ready
    try rig.store.save(record)
    _ = try rig.store.saveSummary(
      "We agreed on a price.", origin: .userEdited, inputs: nil, meeting: record.id)
    let text = "Hello Dana"
    let row = Transcript(
      id: record.transcriptID, text: text, backendType: .parakeet,
      speakerAnalysis: .labeled(count: 1), speakerNames: ["sys:1": "Dana Li"],
      turns: [
        Turn(
          id: "t0", speakerId: "sys:1", startMs: 0, endMs: 900,
          originalTextRange: 0..<text.utf16.count)
      ], meetingID: record.id)
    try await rig.transcripts.saveAndShowDurably(row)
    if cutShortByQuit {
      let request = PendingNote(
        phase: .writing, action: .create, byClick: true, place: place,
        parts: NoteParts(transcript: true), title: "Pricing review", sourceHash: "", at: Date())
      try rig.store.saveSentNote(
        SentNote(pending: request), for: .obsidian, meeting: record.id)
    }
    let history = rig.attachCatalog()
    defer { history.remove() }
    let coordinator = MeetingWiring.make(rig.inputs)
    let sender = try #require(coordinator.noteSender)
    coordinator.launch()
    rig.transcripts.startHistoryCatalog()
    if cutShortByQuit {
      // Nothing here may ask the sender first: only the launch can finish the note.
      #expect(await rig.lineBox.waitForLine(containing: "app=obsidian action=create outcome=done"))
    } else {
      await MeetingCoordinatorTests.eventually("can be sent") {
        sender.menuState(record.id, .obsidian) == .canSend
      }
      sender.send(record.id, app: .obsidian, place: place, parts: NoteParts(transcript: true))
    }
    await MeetingCoordinatorTests.eventually("saved") {
      sender.menuState(record.id, .obsidian) == .sent(canUpdate: false)
    }
    let folder = vault.appendingPathComponent("Clients")
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    #expect(names.count == 1)
    let name = try #require(names.first)
    #expect(name.hasSuffix("Pricing review.md"))
    let note = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    for part in ["We agreed on a price.", "Dana Li", "Hello Dana"] { #expect(note.contains(part)) }
    #expect(rig.lineBox.lines.contains { $0.contains("app=obsidian") && $0.contains("done") })
    for secret in ["Pricing", "Dana", "Clients", vault.path] {
      #expect(rig.lineBox.lines.allSatisfy { !$0.contains(secret) })
    }

    await history.settle()
    #expect(sender.menuState(record.id, .obsidian) == .sent(canUpdate: false))
    let failure = await rig.transcripts.renameSpeaker(
      id: row.id, speakerId: "sys:1", name: "Dana Lim", isMeeting: true)
    #expect(failure == nil)
    history.changes.externalChange(.transcript(row.id))
    await MeetingCoordinatorTests.eventually("the new name can be sent") {
      sender.menuState(record.id, .obsidian) == .sent(canUpdate: true)
    }

    await rig.transcripts.delete(row)
    await MeetingCoordinatorTests.eventually("meeting gone") { coordinator.meetings.isEmpty }
    #expect(FileManager.default.fileExists(atPath: rig.store.folder(for: record.id).path) == false)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == names)
  }

  enum LastThing: CaseIterable {
    /// Nothing: the meeting became ready while the app was closed.
    case launch
    case clientRule, calendarSetting, calendarAccess
  }

  /// #5652: when this fails, a client's note never goes by itself, or goes to Meetings.
  @Test(
    "a ready meeting goes to its client's folder by itself once nothing stops it any more",
    arguments: LastThing.allCases)
  func noteGoesByItself(_ last: LastThing) async throws {
    let rig = try Rig()
    let vault = rig.root.appendingPathComponent("Vault", isDirectory: true)
    for folder in [".obsidian", "Meetings", "Acme"] {
      try FileManager.default.createDirectory(
        at: vault.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    func place(_ folder: String) -> NotePlace {
      .obsidian(vaultPath: vault.path, bookmark: nil, folder: folder)
    }
    rig.calendarAccess.withLock { $0 = last == .calendarAccess ? .denied : .granted }
    let settings = rig.inputs.settings
    settings.meetingUseCalendarForNames = last != .calendarSetting
    let since = Date(timeIntervalSinceNow: -60 * 60)
    let noteApps = rig.inputs.noteApps
    noteApps.save {
      $0[.obsidian] = .init(
        isOn: true, parts: NoteParts(summary: false, ownNotes: true, transcript: true),
        meetings: place("Meetings"))
      $0.clients = [
        .init(
          name: "Acme", domains: ["acme.com"], place: place("Acme"),
          automaticSince: last == .clientRule ? nil : since)
      ]
      // Without the calendar, everyone goes to Meetings.
      if last == .launch || last == .clientRule {
        $0.everyoneElse = .init(app: .obsidian, automaticSince: since)
      }
    }

    var record = MeetingRecord(
      title: "Sync", engine: .parakeet, trackStatus: [.microphone: .captured])
    try rig.store.create(record)
    record.state = .ready
    try rig.store.save(record)
    try rig.store.appendFacts(MeetingSendRulesTests.callFacts(), meeting: record.id)
    try rig.store.saveCallSpeakers(
      CallSpeakerLog(
        surface: .meet, source: .rules, status: .observed, lag: nil, rules: nil,
        roster: CallSpeakerRoster(names: ["Dana Lee"], selfNames: []),
        rosterFromParticipantList: true, observations: []), meeting: record.id)
    _ = try rig.store.saveNotes("We agreed.", revision: 1, meeting: record.id)
    try await rig.transcripts.saveAndShowDurably(
      Transcript(
        id: record.transcriptID, text: "Hello Dana", backendType: .parakeet, meetingID: record.id))
    let history = rig.attachCatalog()
    defer { history.remove() }
    let coordinator = MeetingWiring.make(rig.inputs)
    let sender = try #require(coordinator.noteSender)
    // As the app does it.
    noteApps.onChange = { [weak sender] in sender?.lookAtWaiting() }
    coordinator.launch()
    rig.transcripts.startHistoryCatalog()

    if last == .calendarSetting || last == .calendarAccess {
      await MeetingCoordinatorTests.eventually("the page says why") {
        sender.lines(for: record.id).contains {
          if case .notByItself(_, client: "Acme", .calendarOff) = $0 { return true }
          return false
        }
      }
    }
    switch last {
    case .launch: break
    case .clientRule:
      await MeetingCoordinatorTests.eventually("launched") { coordinator.hasReadEveryMeeting }
      noteApps.save { $0.clients[0].automaticSince = since }
    case .calendarSetting: settings.meetingUseCalendarForNames = true
    case .calendarAccess:
      rig.calendarAccess.withLock { $0 = .granted }
      await rig.inputs.permissions.refreshCalendarStatusAsync()
    }
    #expect(await rig.lineBox.waitForLine(containing: "app=obsidian action=create outcome=done"))
    func notes(in folder: String) throws -> Int {
      try FileManager.default.contentsOfDirectory(
        atPath: vault.appendingPathComponent(folder).path
      ).count
    }
    #expect(try notes(in: "Acme") == 1)
    #expect(try notes(in: "Meetings") == 0)
    for secret in ["Acme", "acme", "Dana", vault.path] {
      #expect(rig.lineBox.lines.allSatisfy { !$0.contains(secret) })
    }
  }

  @Test("History's Delete All marks the meeting, then EnviousMeet removes its folder")
  func historyDeleteAllRoutesThroughMeetings() async throws {
    let rig = try Rig()
    let coordinator = MeetingWiring.make(rig.inputs)
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try rig.store.create(record)
    record.state = .ready
    try rig.store.save(record)
    coordinator.launch()
    // Delete All marks only listed meetings; one still being listed is refused (#3973 C2).
    await MeetingCoordinatorTests.eventually("listed") { coordinator.meetings.count == 1 }
    try await rig.transcripts.saveAndShowDurably(
      Transcript(
        id: record.transcriptID, text: "standup", backendType: .parakeet, meetingID: record.id))

    await rig.transcripts.deleteAll()
    await MeetingCoordinatorTests.eventually("meeting gone") { coordinator.meetings.isEmpty }
    #expect(FileManager.default.fileExists(atPath: rig.store.folder(for: record.id).path) == false)
  }

  @Test("Delete All keeps every row and the audio when a meeting cannot be marked")
  func historyDeleteAllRefusesUnmarked() async throws {
    let rig = try Rig()
    let coordinator = MeetingWiring.make(rig.inputs)
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try rig.store.create(record)
    record.state = .ready
    try rig.store.save(record)
    let folder = rig.store.folder(for: record.id)
    try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 8_000)
    coordinator.launch()
    // Listed first, so the refusal comes from the unwritable folder (#3973 C2).
    await MeetingCoordinatorTests.eventually("listed") { coordinator.meetings.count == 1 }
    let row = Transcript(
      id: record.transcriptID, text: "standup", backendType: .parakeet, meetingID: record.id)
    try await rig.transcripts.saveAndShowDurably(row)
    // The meeting's record cannot be rewritten: its folder refuses new files.
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }

    await rig.transcripts.deleteAll()
    #expect(rig.transcripts.actionFailure == .deleteAll, "the refusal is shown")
    #expect(rig.transcripts.hasRow(id: row.id))
    #expect(try rig.store.segmentFiles(meeting: record.id).count == 1)
    #expect(try rig.store.load(id: record.id).deletionRequested == false)
    #expect(coordinator.meetings.count == 1)
  }

  @Test("meeting correction preserves source ranges and writes only to an unchanged saved row")
  func correctedMeetingRow() async throws {
    let rig = try Rig()
    let ordinarySpeech =
      " brought the notes that we wrote during the planning meeting on Monday morning. "
      + "The team reviewed the questions from the notes and decided to bring them back again "
      + "at the very next meeting on Friday afternoon."
    let first = "Sunny" + ordinarySpeech
    let gap = "Sunny said [Could not transcribe 1:00 to 1:30]"
    let raw = first + "\n\n" + gap
    let turns = [
      Turn(
        id: "spoken", speakerId: "mic:you", startMs: 0, endMs: 1000,
        originalTextRange: 0..<first.utf16.count, wasPolished: true, granularity: .word),
      Turn(
        id: "gap", speakerId: "sys:guest", startMs: 1000, endMs: 2000,
        originalTextRange: (first.utf16.count + 2)..<raw.utf16.count,
        wasPolished: true, granularity: .word),
    ]
    let meetingID = UUID()
    let rowID = UUID()
    let previous = Transcript(
      id: rowID, text: raw, speakerAnalysis: .labeled(count: 2),
      speakerNames: ["mic:you": "Diana"], turns: turns,
      speakerNameSources: ["mic:you": .manual], meetingID: meetingID,
      meetingTranscriptAttemptID: UUID())
    try await rig.transcripts.saveAndShowDurably(previous)
    let plain = Transcript(
      id: rowID, text: raw, speakerAnalysis: .labeled(count: 2), turns: turns,
      meetingID: meetingID, meetingTranscriptAttemptID: UUID())
    var published: Transcript?
    try await rig.transcripts.saveAndShowDurably(plain, didPublish: { published = $0 })
    let base = try #require(published)
    #expect(base.speakerNames?["mic:you"] == "Diana")
    let lookups = WordCorrector.buildLookups(
      words: [CustomWord(canonical: "Sunee-Lee", aliases: ["Sunny"])])
    let started = ContinuousClock.now
    let deadline = started.advanced(by: .seconds(1))
    var admitted = 0
    let expired = await MeetingWiring.correctedTurns(
      turns, rawText: raw, lookups: lookups, deadline: deadline,
      isAdmitted: {
        admitted += 1
        return true
      },
      wakes: rig.wakes, canWrite: { true }, setWaiting: { _ in },
      now: { admitted < 2 ? started : deadline })
    // The preparation and first matcher unit were admitted, but the second piece wasn't.
    #expect(admitted == 2)
    #expect(expired == nil)
    #expect(try await rig.transcripts.durableRow(id: base.id)?.processedText == nil)
    let output = try #require(
      await MeetingWiring.correctedTurns(
        turns, rawText: raw, lookups: lookups, deadline: .now.advanced(by: .seconds(10)),
        isAdmitted: { true }, wakes: rig.wakes, canWrite: { true }, setWaiting: { _ in }))
    #expect(output.text == "Sunee-Lee" + ordinarySpeech + "\n\n" + gap)
    #expect(output.turns[0].originalTextRange == turns[0].originalTextRange)
    #expect(output.turns[0].startMs == turns[0].startMs)
    #expect(output.turns[1] == turns[1])
    #expect(
      try await rig.transcripts.applyMeetingWordCorrections(
        to: base, text: output.text, turns: output.turns, canWrite: { true }))
    let stored = try #require(await rig.transcripts.durableRow(id: base.id))
    #expect(stored.text == raw)
    #expect(stored.displayText == output.text)
    #expect(stored.speakerNames?["mic:you"] == "Diana")
    #expect(stored.polishedText == nil)
    // An intervening edit leaves a different saved base, even with the same generation.
    try await rig.transcripts.saveAndShowDurably(base)
    #expect(
      await rig.transcripts.renameSpeaker(
        id: base.id, speakerId: "mic:you", name: "Priya", isMeeting: true) == nil)
    #expect(try await rig.transcripts.durableRow(id: base.id)?.speakerNames?["mic:you"] == "Priya")
    #expect(
      try await rig.transcripts.applyMeetingWordCorrections(
        to: base, text: output.text, turns: output.turns, canWrite: { true }) == false)
    try await rig.transcripts.removeRow(id: base.id)
    #expect(
      try await rig.transcripts.applyMeetingWordCorrections(
        to: base, text: output.text, turns: output.turns, canWrite: { true }) == false)
    #expect(try await rig.transcripts.durableRow(id: base.id) == nil)
  }

  @Test("the lane's order: dictation first, then a final pass over a local summary (R50)")
  func laneOrder() {
    let lane = MeetingLocalModelLane()
    var dictating = false
    let final = MeetingWiring.admission(lane: lane, dictationIdle: { !dictating })
    #expect(final())
    dictating = true
    #expect(!final(), "nothing starts while the user dictates")
    dictating = false
    lane.summaryQueued()
    #expect(final(), "a final pass goes before a waiting summary")
    lane.beginSummaryCall()
    #expect(!final(), "a running summary call is never joined by a final pass unit")
    lane.endSummaryCall()
    lane.summaryFinished()
    #expect(final())
  }

  /// #4052: when this fails, a Mac that dictates with Parakeet loads a second Parakeet for the
  /// meeting transcript, or a dictation records over the meeting's decode.
  @Test(
    "Parakeet dictation: the real final pass decodes on dictation's engine under the lease, whole runs"
  )
  func realFinalPassSharesDictationsEngine() async throws {
    let rig = try Rig()
    rig.dictation.backend = .parakeet
    rig.dictation.published = Self.selection("served-\(UUID().uuidString)")
    // No meeting-owned model: if the pass touched its own engine it would fail on this.
    rig.selectionBox.selection = nil
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let folder = try MeetingAudioFixture.folder("meeting-wiring-shared")
    // Microphone: 0-2 s and 10-12 s (two runs across a gap). Call sound: 0-3 s.
    let mic = MeetingTrackAudio(files: [
      (
        url: try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 32_000),
        startMs: 0
      ),
      (
        url: try MeetingAudioFixture.writeSegment(
          in: folder, index: 2, startMs: 10_000, frames: 32_000),
        startMs: 10_000
      ),
    ])
    let callFolder = try MeetingAudioFixture.folder("meeting-wiring-shared-call")
    let call = MeetingTrackAudio(files: [
      (
        url: try MeetingAudioFixture.writeSegment(
          in: callFolder, track: .callSound, index: 1, startMs: 0, frames: 48_000),
        startMs: 0
      )
    ])
    #expect(mic.runs.count == 2)
    // Every decode fails twice (the fake cannot transcribe), so each run is a gap marker and no
    // speaker analysis runs; the engine path is what this test reads.
    let result = try await job.runTestAttempt(
      tracks: [.microphone: mic, .callSound: call], language: nil, checkpoint: nil
    ) { _ in }
    #expect(result.failedPieces == 3)
    // One unpadded decode per run, retried once: call sound first, then the two microphone runs.
    #expect(
      rig.dictation.decodes.map(\.samples) == [48_000, 48_000, 32_000, 32_000, 32_000, 32_000])
    #expect(
      rig.dictation.decodes.allSatisfy { $0.holder == .meeting },
      "every decode ran under the meeting's lease")
    // #3973 C1: the identity probe, then each decode attempt as one engine operation, acquired
    // and released on its own: seven acquisitions, readiness drives, timer suppressions and
    // recovery wakes.
    #expect(rig.dictation.readyCalls == 7)
    #expect(rig.dictation.disarms == 7)
    #expect(rig.dictation.rearms == 7)
    #expect(rig.dictation.rechecks == 7)
    #expect(rig.lease.isBusy == false, "the engine is back for dictation")
    #expect(job.isOwnModelResident == false)
    #expect(job.isEngineResident == false)
    // The pass is named by its timeline end (12 s, the microphone's), not the summed audio (7 s).
    #expect(
      rig.lineBox.lines.contains {
        $0.hasPrefix("meeting engine route=shared total meeting=- heldMs=")
          && $0.hasSuffix(" meetingSeconds=12")
      },
      "lines: \(rig.lineBox.lines)")
    #expect(rig.changeCounter.count > 0)
  }

  /// A decode the test holds open, released on demand.
  @MainActor
  final class DecodeGate {
    private var parked: [CheckedContinuation<Void, Never>] = []
    private(set) var entered = 0
    private var enteredWaiters: [(count: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    func hold() async {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        // The release continuation is installed before arrival is announced.
        parked.append(c)
        entered += 1
        let ready = enteredWaiters.filter { $0.count <= entered }
        enteredWaiters.removeAll { $0.count <= entered }
        ready.forEach { $0.continuation.resume(returning: true) }
      }
    }
    /// True once `count` decodes are parked here (now or later); false after 5 s.
    func waitForEntered(_ count: Int) async -> Bool {
      if entered >= count { return true }
      return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
        enteredWaiters.append((count, c))
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(5))  // deadline-fallback: bounds the signal wait
          guard let self else { return }
          let expired = self.enteredWaiters.filter { $0.count == count }
          self.enteredWaiters.removeAll { $0.count == count }
          expired.forEach { $0.continuation.resume(returning: false) }
        }
      }
    }
    func releaseAll() {
      parked.forEach { $0.resume() }
      parked.removeAll()
    }
  }

  // MARK: - #3973 C1 One engine operation at a time

  /// Two microphone runs, so the pass has two engine operations.
  private static func twoRuns(_ name: String) throws -> MeetingTrackAudio {
    let folder = try MeetingAudioFixture.folder(name)
    return MeetingTrackAudio(files: [
      (
        url: try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 16_000),
        startMs: 0
      ),
      (
        url: try MeetingAudioFixture.writeSegment(
          in: folder, index: 2, startMs: 5_000, frames: 16_000), startMs: 5_000
      ),
    ])
  }

  /// A dictation pressed during a meeting decode reserves the next turn. The decode keeps the
  /// engine until it physically returns; then the operation gives everything back and the
  /// dictation holds the engine (before its driver is active: the meeting still does not decode);
  /// the checkpoint write after the decode holds nothing; and when the dictation ends the meeting
  /// takes the engine again for its next run.
  @Test("a dictation waiting during a meeting decode gets the engine when that decode ends")
  func aWaitingDictationGetsTheEngineAfterTheCurrentDecode() async throws {
    let rig = try Rig()
    rig.dictation.backend = .parakeet
    rig.dictation.published = Self.selection("served-\(UUID().uuidString)")
    rig.dictation.hears = true
    let gate = DecodeGate()
    rig.dictation.onDecode = { await gate.hold() }
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let saves = SaveProbe(lease: rig.lease)
    let meetingID = UUID()
    let run = Task { @MainActor in
      try await job.runTestAttempt(
        tracks: [.microphone: try Self.twoRuns("meeting-wiring-handoff")], language: nil,
        checkpoint: .init(meetingID: meetingID, load: { nil }, save: { _ in await saves.record() })
      ) { _ in }
    }
    #expect(await gate.waitForEntered(1))
    #expect(rig.lease.currentHolder == .meeting)

    // The press reserves; the decode is still physically running, so it keeps the engine.
    let lease = rig.lease
    let reserved = ReservationSignal()
    let dictation = Task { @MainActor in await lease.waitForReservedTurn { reserved.deliver($0) } }
    #expect(await reserved.value() != nil, "the press never reserved")
    #expect(lease.hasPendingReservation)
    #expect(rig.lease.currentHolder == .meeting, "a running decode is never interrupted")

    gate.releaseAll()
    let token = await dictation.value
    #expect(token?.holder == .dictation, "the decode's release handed the turn to dictation")
    #expect(await rig.lineBox.waitForLine(containing: "route=shared released"))
    #expect(rig.dictation.rearms >= 1, "timer suppression ended with the operation")
    // The dictation holds the engine but has not started recording yet: no meeting decode.
    #expect(rig.dictation.decodes.count == 1)

    guard let token else { return }
    rig.lease.release(token)
    #expect(await gate.waitForEntered(2), "the meeting resumed with its next run")
    #expect(rig.lease.currentHolder == .meeting, "taken again for the second run")
    gate.releaseAll()
    _ = try await run.value
    #expect(!saves.leaseHolders.isEmpty, "the pass saved checkpoints")
    #expect(saves.leaseHolders.allSatisfy { $0 != .meeting }, "a checkpoint write held the engine")
    // The identity probe and the two runs' operations.
    #expect(rig.lineBox.lines.filter { $0.contains("route=shared claimed") }.count == 3)
    #expect(rig.lineBox.lines.filter { $0.contains("route=shared released") }.count == 3)
    #expect(rig.lease.isBusy == false)
  }

  /// Checkpoint saves run with the engine free (#3973 C1): while a save is parked, a dictation
  /// takes the engine at once. Also when part of a checkpoint is reused: the identity check
  /// before reuse gives its claim straight back, so the reused track's save holds nothing either.
  @Test("a dictation takes the engine while a checkpoint save is parked, also on partial reuse")
  func checkpointSavesHoldNoEngine() async throws {
    let rig = try Rig()
    rig.dictation.backend = .parakeet
    rig.dictation.published = Self.selection("served-\(UUID().uuidString)")
    rig.dictation.hears = true
    let folder = try MeetingAudioFixture.folder("meeting-wiring-saves")
    let callFolder = try MeetingAudioFixture.folder("meeting-wiring-saves-call")
    let tracks: [MeetingTrackKind: MeetingTrackAudio] = [
      .callSound: MeetingTrackAudio(files: [
        (
          url: try MeetingAudioFixture.writeSegment(
            in: callFolder, track: .callSound, index: 1, startMs: 0, frames: 16_000), startMs: 0
        )
      ]),
      .microphone: MeetingTrackAudio(files: [
        (
          url: try MeetingAudioFixture.writeSegment(
            in: folder, index: 1, startMs: 0, frames: 16_000), startMs: 0
        )
      ]),
    ]
    let store = CheckpointBox()
    let meetingID = UUID()

    // Fresh pass: the first save is parked; dictation takes the engine meanwhile.
    for reuse in [false, true] {
      if reuse {
        // Keep the call-sound track, drop the microphone's: a partly reused checkpoint.
        guard var stored = store.stored else {
          Issue.record("the first pass saved no checkpoint")
          return
        }
        stored.tracks[.microphone] = nil
        store.stored = stored
      }
      store.parkNextSave()
      let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
      let decodesBefore = rig.dictation.decodes.count
      let run = Task { @MainActor in
        try await job.runTestAttempt(
          tracks: tracks, language: nil,
          checkpoint: .init(
            meetingID: meetingID, load: { await store.load() },
            save: { await store.save($0) })
        ) { _ in }
      }
      #expect(await store.waitForParkedSave(), "no checkpoint save was parked")
      #expect(rig.lease.currentHolder == nil, "a parked checkpoint save held the engine")
      let token = await rig.lease.waitForReservedTurn { _ in
        Issue.record("a dictation had to wait behind a checkpoint save")
      }
      #expect(token?.holder == .dictation)
      if let token { rig.lease.release(token) }
      store.releaseSave()
      _ = try await run.value
      if reuse {
        #expect(
          rig.dictation.decodes.count - decodesBefore == 1,
          "only the microphone was decoded again; the call sound was reused")
      }
    }
    #expect(store.saves > 0)
    #expect(rig.lease.isBusy == false)
  }

  /// A press that waited and was then withdrawn takes nothing: the meeting's next operation goes
  /// on, woken by the withdrawal, with no dictation in between.
  @Test("a withdrawn dictation reservation lets the meeting's next decode go on")
  func aWithdrawnReservationLetsTheMeetingGoOn() async throws {
    let rig = try Rig()
    rig.dictation.backend = .parakeet
    rig.dictation.published = Self.selection("served-\(UUID().uuidString)")
    rig.dictation.hears = true
    let gate = DecodeGate()
    rig.dictation.onDecode = { await gate.hold() }
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let run = Task { @MainActor in
      try await job.runTestAttempt(
        tracks: [.microphone: try Self.twoRuns("meeting-wiring-withdrawn")], language: nil,
        checkpoint: nil
      ) { _ in }
    }
    #expect(await gate.waitForEntered(1))
    let lease = rig.lease
    let reserved = ReservationSignal()
    let dictation = Task { @MainActor in await lease.waitForReservedTurn { reserved.deliver($0) } }
    guard let reservation = await reserved.value() else {
      Issue.record("the press never reserved")
      return
    }
    #expect(lease.cancelReservation(reservation))
    #expect(await dictation.value == nil, "a withdrawn press takes no turn")
    gate.releaseAll()
    #expect(await gate.waitForEntered(2), "the meeting went on to its next run")
    gate.releaseAll()
    _ = try await run.value
    #expect(rig.lease.isBusy == false)
  }

  /// Dictation on Whisper, the meeting on its own Parakeet. A switch of dictation into Parakeet
  /// during the meeting's decode waits for that ONE operation: its own copy is unloaded and its
  /// claim released at the operation's end, the switch then applies, and the meeting's next run
  /// borrows dictation's Parakeet. No second Parakeet is ever loaded beside the meeting's.
  @Test("a switch into Parakeet waits for one own-Parakeet operation, then the pass shares")
  func aSwitchIntoParakeetWaitsForOneOwnOperation() async throws {
    let rig = try Rig()
    rig.dictation.backend = .whisper
    rig.dictation.hears = true
    rig.selectionBox.selection = Self.selection("own-\(UUID().uuidString)")
    rig.ownBackends.usesFake.withLock { $0 = true }
    await rig.ownBackends.backend.parkPrepares()
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let fake = FakeEngineDeps(selected: .whisper, active: .whisper)
    fake.meetingOwnParakeetResident = { job.isOwnModelResident }
    let coordinator = fake.makeStartedCoordinator()
    let run = Task { @MainActor in
      try await job.runTestAttempt(
        tracks: [.microphone: try Self.twoRuns("meeting-wiring-own-switch")], language: nil,
        checkpoint: nil
      ) { _ in }
    }
    let own = rig.ownBackends.backend
    #expect(await own.waitForParkedPrepare(), "the first operation never loaded its own model")
    #expect(job.isOwnModelResident)

    // The user picks Parakeet for dictation: held while the meeting's copy is in use.
    fake.selected = .parakeet
    rig.dictation.switchSettled = false
    coordinator.poke(.settingsChanged)
    #expect(await enginePoll { coordinator.status.blockedReason == .pipelineActive })
    #expect(fake.switchCount == 0)

    await own.releasePrepare()
    // The second release line: the first is the identity probe's.
    #expect(await rig.lineBox.waitForLine(containing: "route=own released", count: 2))
    #expect(job.isOwnModelResident == false, "the operation's end unloaded the meeting's copy")
    // Production's `workChanged` pokes the coordinator; here the test pokes for it.
    coordinator.poke(.parakeetUpgradeOwed)
    #expect(await enginePoll { fake.active == .parakeet })
    #expect(fake.switchCount == 1)
    rig.dictation.backend = .parakeet
    rig.dictation.published = Self.selection("served-\(UUID().uuidString)")
    rig.dictation.switchSettled = true
    rig.wakes.poke()
    _ = try await run.value
    #expect(rig.ownBackends.made.withLock { $0 } == 1, "the second run built no own Parakeet")
    #expect(rig.dictation.decodes.count == 1, "the second run decoded on dictation's Parakeet")
    #expect(rig.dictation.decodes.first?.holder == .meeting)
    #expect(rig.lease.isBusy == false)
  }

  @Test("a cancel during a shared decode keeps the lease until the decode physically returns")
  func cancelDuringSharedDecodeKeepsLease() async throws {
    let rig = try Rig()
    rig.dictation.backend = .parakeet
    rig.dictation.published = Self.selection("served-\(UUID().uuidString)")
    let gate = DecodeGate()
    rig.dictation.onDecode = { await gate.hold() }
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let folder = try MeetingAudioFixture.folder("meeting-wiring-cancel")
    let url = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 32_000)
    let run = Task { @MainActor in
      try await job.runTestAttempt(
        tracks: [.microphone: MeetingTrackAudio(files: [(url: url, startMs: 0)])], language: nil,
        checkpoint: nil
      ) { _ in }
    }
    #expect(await gate.waitForEntered(1))
    job.cancel()
    // The decode is still inside the engine: dictation stays out.
    #expect(rig.lease.currentHolder == .meeting)
    gate.releaseAll()
    await #expect(throws: MeetingTranscriptionJob.JobError.cancelled) { _ = try await run.value }
    #expect(rig.lease.isBusy == false, "released once the decode returned")
    #expect(rig.dictation.decodes.count == 1, "no decode starts after the cancel")
  }

  @Test("memory pressure mid-pass gives the engine back, then takes it again for the next run")
  func memoryPressureReleasesAndReacquires() async throws {
    let rig = try Rig()
    rig.dictation.backend = .parakeet
    rig.dictation.published = Self.selection("served-\(UUID().uuidString)")
    let gate = DecodeGate()
    rig.dictation.onDecode = { await gate.hold() }
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let folder = try MeetingAudioFixture.folder("meeting-wiring-pressure")
    let audio = MeetingTrackAudio(files: [
      (
        url: try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 16_000),
        startMs: 0
      ),
      (
        url: try MeetingAudioFixture.writeSegment(
          in: folder, index: 2, startMs: 5_000, frames: 16_000), startMs: 5_000
      ),
    ])
    let run = Task { @MainActor in
      try await job.runTestAttempt(tracks: [.microphone: audio], language: nil, checkpoint: nil) {
        _ in
      }
    }
    // First run, first attempt: pressure rises while it decodes.
    #expect(await gate.waitForEntered(1))
    rig.pressure.receive(.warning)
    gate.releaseAll()
    // #3973 C1: the attempt's operation gives the engine back (the route's release line is
    // the subject's own signal; the first line is the identity probe's), and its retry, a new
    // operation, waits for normal holding nothing.
    #expect(await rig.lineBox.waitForLine(containing: "route=shared released", count: 2))
    #expect(rig.lease.isBusy == false, "the engine is given back while pressure lasts")
    #expect(gate.entered == 1, "no decode starts under pressure")
    rig.pressure.receive(.normal)
    #expect(await gate.waitForEntered(2))
    #expect(rig.lease.currentHolder == .meeting, "taken again for the retry")
    gate.releaseAll()
    #expect(await gate.waitForEntered(3))
    gate.releaseAll()
    #expect(await gate.waitForEntered(4))
    gate.releaseAll()
    _ = try await run.value
    #expect(rig.lease.isBusy == false)
    #expect(rig.lineBox.lines.filter { $0.contains("route=shared released") }.count == 5)
    #expect(rig.lineBox.lines.filter { $0.contains("route=shared claimed") }.count == 5)
  }

  @Test(
    "Parakeet dictation: a heard meeting keeps every word, builds no own engine, frees the engine before speakers"
  )
  func realFinalPassHeardTranscript() async throws {
    let rig = try Rig()
    rig.dictation.backend = .parakeet
    rig.dictation.published = Self.selection("served-\(UUID().uuidString)")
    rig.dictation.hears = true
    rig.selectionBox.selection = Self.selection("own-\(UUID().uuidString)")
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let folder = try MeetingAudioFixture.folder("meeting-wiring-heard")
    let audio = MeetingTrackAudio(files: [
      (
        url: try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 48_000),
        startMs: 0
      ),
      (
        url: try MeetingAudioFixture.writeSegment(
          in: folder, index: 2, startMs: 10_000, frames: 32_000), startMs: 10_000
      ),
    ])
    let result = try await job.runTestAttempt(
      tracks: [.microphone: audio], language: nil, checkpoint: nil
    ) { _ in }
    // One decode per run, the whole run each time.
    #expect(rig.dictation.decodes.map(\.samples) == [48_000, 32_000])
    #expect(rig.dictation.decodes.allSatisfy { $0.holder == .meeting })
    // Every heard word reaches the composed transcript, in order.
    let words = result.composition.text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(
      String.init)
    #expect(
      words == ["word0", "word1", "word2", "word0", "word1"],
      "transcript: \(result.composition.text)")
    #expect(result.failedPieces == 0)
    // Speaker analysis ran once, after the engine was given back to dictation.
    #expect(rig.speakers.calls == 1)
    #expect(rig.speakers.leaseBusyAtStart == [false])
    // The meeting never built its own Parakeet.
    #expect(rig.ownBackends.made.withLock { $0 } == 0)
  }

  @Test(
    "Whisper dictation: a switch to Parakeet waits while the pass's own Parakeet loads, then applies"
  )
  func switchWaitsForOwnParakeetLoad() async throws {
    let rig = try Rig()
    rig.dictation.backend = .whisper
    rig.selectionBox.selection = Self.selection("own-\(UUID().uuidString)")
    rig.ownBackends.usesFake.withLock { $0 = true }
    await rig.ownBackends.backend.parkPrepares()
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let fake = FakeEngineDeps(selected: .whisper, active: .whisper)
    fake.meetingOwnParakeetResident = { job.isOwnModelResident }
    let coordinator = fake.makeStartedCoordinator()
    let folder = try MeetingAudioFixture.folder("meeting-wiring-own-load")
    let url = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 16_000)
    let run = Task { @MainActor in
      try await job.runTestAttempt(
        tracks: [.microphone: MeetingTrackAudio(files: [(url: url, startMs: 0)])], language: nil,
        checkpoint: nil
      ) { _ in }
    }
    // The pass's own Parakeet is loading (parked in prepare).
    let loading = rig.ownBackends.backend
    #expect(await loading.waitForParkedPrepare(), "the pass never started loading its own model")
    #expect(rig.ownBackends.made.withLock { $0 } == 1)
    #expect(job.isOwnModelResident)
    // The user switches dictation to Parakeet: held, no Parakeet loads beside the meeting's.
    fake.selected = .parakeet
    coordinator.poke(.settingsChanged)
    #expect(await enginePoll { coordinator.status.blockedReason == .pipelineActive })
    #expect(fake.switchCount == 0)
    await loading.releasePrepare()
    _ = try await run.value
    #expect(job.isOwnModelResident == false)
    // The pass's end pokes the coordinator (production's workChanged); the switch applies.
    coordinator.poke(.parakeetUpgradeOwed)
    #expect(await enginePoll { fake.active == .parakeet })
    #expect(fake.switchCount == 1)
  }

  @Test(
    "Whisper dictation: the real final pass never takes the lease or readies dictation's engine")
  func realFinalPassOwnEngineUnderWhisper() async throws {
    let rig = try Rig()
    rig.dictation.backend = .whisper
    rig.selectionBox.selection = Self.selection("own-missing-\(UUID().uuidString)")
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let folder = try MeetingAudioFixture.folder("meeting-wiring-own")
    let url = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 32_000)
    _ = try? await job.runTestAttempt(
      tracks: [.microphone: MeetingTrackAudio(files: [(url: url, startMs: 0)])], language: nil,
      checkpoint: nil
    ) { _ in }
    #expect(rig.lease.admissionEpoch == 0)
    #expect(rig.dictation.readyCalls == 0)
    #expect(rig.dictation.decodes.isEmpty)
  }

  @Test(
    "#3973 C3: a shared Whisper operation re-arms unload timers only when no one took the engine meanwhile"
  )
  func sharedWhisperRouteLeavesTimersToTheHolder() async throws {
    let lease = EngineLease()
    var rearms = 0
    let route = MeetingWhisperRoute(
      dependencies: .init(
        isAdmitted: { true }, isDictationIdle: { true }, isSwitchSettled: { true },
        activeBackend: { .whisper }, wakes: MeetingWakeSignal(),
        admission: .live(lease: lease, as: .meeting), ensureDictationReady: { .ready },
        modelPath: { "/models/turbo.gguf" }, modelIdentity: { "turbo" },
        transcribeShared: { samples, _ in DictationSide.heard(samples) },
        disarmEngineTimers: {}, rearmEngineTimers: { rearms += 1 },
        ownLoad: { _ in }, ownTranscribe: { samples, _ in DictationSide.heard(samples) },
        ownUnload: {}, ownResidencyEnded: {}, log: { _ in }))

    // Control: nobody took the engine, so the operation's end re-arms the timers.
    try await route.acquire()
    #expect(route.route == .shared)
    await route.endModelUse()
    #expect(rearms == 1)

    // Transcribe a File takes the engine while the meeting decodes on it.
    try await route.acquire()
    guard case .granted(let token) = lease.admit(.fileImport) else {
      Issue.record("the import could not take the engine")
      return
    }
    await route.endModelUse()
    #expect(rearms == 1, "the import holds the engine; it re-arms the timers itself")
    _ = lease.release(token)
  }

  @Test("the real job fails cleanly when no model is installed, and holds no model claim")
  func realJobWithoutModel() async throws {
    let rig = try Rig()
    rig.selectionBox.selection = nil
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let folder = try MeetingAudioFixture.folder("meeting-wiring-job")
    let url = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 32_000)
    let audio = MeetingTrackAudio(files: [(url: url, startMs: 0)])
    await #expect(throws: (any Error).self) {
      _ = try await job.runTestAttempt(tracks: [.microphone: audio], language: nil, checkpoint: nil)
      { _ in }
    }
    #expect(job.isEngineResident == false)
    #expect(job.isUnitInFlight == false)
  }

  @Test("the real job's model claim locks the selected install and releases it with a poke")
  func realJobReleasesClaim() async throws {
    let rig = try Rig()
    // A selection whose directory has no model: the claim is taken, the load fails, and the
    // claim must be released on that failure.
    let missing = Self.selection("missing-\(UUID().uuidString)")
    rig.selectionBox.selection = missing
    let job = MeetingWiring.makeJob(rig.inputs, lane: MeetingLocalModelLane())
    let folder = try MeetingAudioFixture.folder("meeting-wiring-claim")
    let url = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 32_000)
    let audio = MeetingTrackAudio(files: [(url: url, startMs: 0)])
    _ = try? await job.runTestAttempt(tracks: [.microphone: audio], language: nil, checkpoint: nil)
    { _ in }
    #expect(await rig.gate.isInUse(Self.key(missing)) == false)
    #expect(job.isEngineResident == false)
    #expect(rig.changeCounter.count > 0)
  }

  @Test("a refused switch to a missing model readies the running Parakeet")
  func refusedSwitchReadiesRunningEngine() async {
    // The refusal becomes visible only once the press path refreshed the status.
    var refreshed = false
    var runningReadies = 0
    let answer = await MeetingWiring.borrowedEngineReadiness(
      switchRefused: { refreshed },
      ensureSelected: {
        refreshed = true
        return .notInstalled
      },
      readyRunning: {
        runningReadies += 1
        return true
      })
    #expect(answer == .ready)
    #expect(runningReadies == 1)
  }

  @Test("a missing model the coordinator would switch to stays an install error")
  func missingModelWithoutRefusalStaysAnError() async {
    var runningReadies = 0
    let answer = await MeetingWiring.borrowedEngineReadiness(
      switchRefused: { false },
      ensureSelected: { .notInstalled },
      readyRunning: {
        runningReadies += 1
        return true
      })
    #expect(answer == .notInstalled)
    #expect(runningReadies == 0)
  }

  // MARK: - #3973 C3: the engine a pass runs on

  static func whisperEngine(path: String?, deliveryOn: Bool = true) -> MeetingWiring.WhisperEngine {
    MeetingWiring.WhisperEngine(
      modelPath: { path }, modelIdentity: { "whisper-large-v3-turbo-gguf:rev" },
      isDeliveryEnabled: { deliveryOn },
      transcribeShared: { _, _ in throw MeetingEngineYield() },
      ownLoad: { _ in }, ownTranscribe: { _, _ in throw MeetingEngineYield() }, ownUnload: {},
      isReadyForMenu: { path != nil })
  }

  @Test(
    "#3973 C3: Whisper runs when its model is ready; otherwise the whole attempt is Parakeet, with the reason"
  )
  func engineResolution() async {
    let whisper = MeetingAttemptConfiguration(requestedEngine: .whisper, language: .locked("de"))
    let ready = Self.whisperEngine(path: "/models/turbo.gguf")
    let yes: @MainActor () async -> Bool = { true }
    #expect(
      await MeetingWiring.resolve(whisper, whisper: ready, parakeetInstalled: yes)
        == .init(engine: .whisper, effectiveLanguage: "de"))
    #expect(
      await MeetingWiring.resolve(
        whisper, whisper: Self.whisperEngine(path: nil), parakeetInstalled: yes)
        == .init(engine: .parakeet, fallbackReason: .notDownloaded, effectiveLanguage: "de"))
    #expect(
      await MeetingWiring.resolve(
        whisper, whisper: Self.whisperEngine(path: "/models/turbo.gguf", deliveryOn: false),
        parakeetInstalled: yes)
        == .init(engine: .parakeet, fallbackReason: .deliveryDisabled, effectiveLanguage: "de"))
    #expect(
      await MeetingWiring.resolve(whisper, whisper: nil, parakeetInstalled: yes)
        == .init(engine: .parakeet, fallbackReason: .modelUnavailable, effectiveLanguage: "de"))
    let parakeet = MeetingAttemptConfiguration(requestedEngine: .parakeet, language: .auto)
    #expect(
      await MeetingWiring.resolve(parakeet, whisper: nil, parakeetInstalled: yes)
        == .init(engine: .parakeet))
  }

  /// #4578: a meeting whose engine was removed is written by the other downloaded engine, in
  /// both directions; with neither downloaded nothing runs. When this fails, a meeting loses its
  /// transcript although Whisper is on the Mac, or a pass loads (and downloads) a removed engine.
  @Test("#4578: a removed Parakeet falls back to Whisper; with no engine there is no pass")
  func removedParakeetFallsBackToWhisper() async {
    let parakeet = MeetingAttemptConfiguration(requestedEngine: .parakeet, language: .auto)
    let no: @MainActor () async -> Bool = { false }
    #expect(
      await MeetingWiring.resolve(
        parakeet, whisper: Self.whisperEngine(path: "/models/turbo.gguf"), parakeetInstalled: no)
        == .init(engine: .whisper, fallbackReason: .notDownloaded))
    #expect(
      await MeetingWiring.resolve(
        parakeet, whisper: Self.whisperEngine(path: nil), parakeetInstalled: no) == nil)
    let whisper = MeetingAttemptConfiguration(requestedEngine: .whisper, language: .auto)
    #expect(
      await MeetingWiring.resolve(whisper, whisper: nil, parakeetInstalled: no) == nil)
    #expect(
      await MeetingWiring.resolve(
        whisper, whisper: Self.whisperEngine(path: "/models/turbo.gguf", deliveryOn: false),
        parakeetInstalled: no) == nil)
  }

  @Test(
    "#3973 C3: a language only Whisper decodes is Auto on Parakeet, at Start and after a fallback")
  func languageFollowsTheEngine() async {
    // Hawaiian: in Whisper's catalogue, not Parakeet's.
    #expect(MeetingWiring.engineSupports(.whisper, "haw"))
    #expect(!MeetingWiring.engineSupports(.parakeet, "haw"))
    let onParakeet = MeetingAttemptConfiguration(
      requestedEngine: .parakeet, language: .locked("haw"), supports: MeetingWiring.engineSupports)
    #expect(onParakeet.languageIntent == "haw")
    #expect(onParakeet.requestedEffectiveLanguage == nil, "asked as Auto")
    let onWhisper = MeetingAttemptConfiguration(
      requestedEngine: .whisper, language: .locked("haw"), supports: MeetingWiring.engineSupports)
    #expect(onWhisper.requestedEffectiveLanguage == "haw")
    #expect(
      await MeetingWiring.resolve(
        onWhisper, whisper: Self.whisperEngine(path: nil), parakeetInstalled: { true })
        == .init(engine: .parakeet, fallbackReason: .notDownloaded, effectiveLanguage: nil))
  }

  // MARK: - #5414: Cohere

  static func cohereEngine(
    installed: Set<SpeechModelID>, deliveryOn: Bool = true
  ) -> MeetingWiring.CohereEngine {
    MeetingWiring.CohereEngine(
      installed: { installed.contains($0) }, isDeliveryEnabled: { _ in deliveryOn },
      modelPath: { "/models/\($0.rawValue).gguf" }, modelIdentity: { "\($0.rawValue):rev" },
      activeModel: { .parakeet },
      transcribeShared: { _, _, _ in throw MeetingEngineYield() },
      ownLoad: { _, _ in }, ownTranscribe: { _, _ in throw MeetingEngineYield() }, ownUnload: {},
      isReadyForMenu: { installed.contains($0) })
  }

  /// When this fails, a meeting set to a Cohere size runs on a model that is not there, or
  /// History gives the wrong reason for the change.
  @Test("#5414: a Cohere size runs when it is installed; otherwise the next model, with the reason")
  func cohereResolution() async {
    let large = MeetingAttemptConfiguration(requestedEngine: .cohereLarge, language: .locked("de"))
    let yes: @MainActor () async -> Bool = { true }
    func resolved(_ cohere: MeetingWiring.CohereEngine?) async -> MeetingEngineResolution? {
      await MeetingWiring.resolve(large, whisper: nil, cohere: cohere, parakeetInstalled: yes)
    }
    #expect(
      await resolved(Self.cohereEngine(installed: [.cohereLarge]))
        == .init(engine: .cohereLarge, effectiveLanguage: "de"))
    #expect(
      await resolved(Self.cohereEngine(installed: [.cohereSmall]))
        == .init(engine: .cohereSmall, fallbackReason: .notDownloaded, effectiveLanguage: "de"))
    #expect(
      await resolved(Self.cohereEngine(installed: []))
        == .init(engine: .parakeet, fallbackReason: .notDownloaded, effectiveLanguage: "de"))
    #expect(
      await resolved(Self.cohereEngine(installed: [.cohereLarge, .cohereSmall], deliveryOn: false))
        == .init(engine: .parakeet, fallbackReason: .deliveryDisabled, effectiveLanguage: "de"))
    #expect(
      await resolved(nil)
        == .init(engine: .parakeet, fallbackReason: .modelUnavailable, effectiveLanguage: "de"),
      "a build given no Cohere engine")
  }

  /// Japanese: in Cohere's and Whisper's lists, not Parakeet's.
  @Test("#5414: a set language the chosen model does not know moves the meeting to one that does")
  func languageMovesTheMeeting() async {
    let parakeet = MeetingAttemptConfiguration(
      requestedEngine: .parakeet, language: .locked("ja"), supports: MeetingWiring.engineSupports)
    #expect(
      await MeetingWiring.resolve(
        parakeet, whisper: nil, cohere: Self.cohereEngine(installed: [.cohereSmall]),
        parakeetInstalled: { true })
        == .init(
          engine: .cohereSmall, fallbackReason: .languageNotSupported, effectiveLanguage: "ja"))
    #expect(
      await MeetingWiring.resolve(
        parakeet, whisper: nil, cohere: Self.cohereEngine(installed: []),
        parakeetInstalled: { true })
        == .init(engine: .parakeet, effectiveLanguage: nil), "nothing here knows it: Auto")
  }
}

/// #3973 C1: who held the engine at each checkpoint write.
@MainActor
final class SaveProbe {
  let lease: EngineLease
  private(set) var leaseHolders: [SharedEngineHolder?] = []
  init(lease: EngineLease) { self.lease = lease }
  func record() { leaseHolders.append(lease.currentHolder) }
}

/// #3973 C1: an in-memory checkpoint store whose next save can be parked by a test.
@MainActor
final class CheckpointBox {
  var stored: MeetingProcessingCheckpoint?
  private(set) var saves = 0
  private var parkNext = false
  private var parked: CheckedContinuation<Void, Never>?
  private var parkWatcher: CheckedContinuation<Bool, Never>?

  func load() -> MeetingProcessingCheckpoint? { stored }

  func parkNextSave() { parkNext = true }

  func save(_ checkpoint: MeetingProcessingCheckpoint) async {
    saves += 1
    stored = checkpoint
    guard parkNext else { return }
    parkNext = false
    await withCheckedContinuation { continuation in
      parked = continuation
      parkWatcher?.resume(returning: true)
      parkWatcher = nil
    }
  }

  /// True once a save is parked; false after 5 s.
  func waitForParkedSave() async -> Bool {
    if parked != nil { return true }
    return await withCheckedContinuation { continuation in
      parkWatcher = continuation
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(5))  // deadline-fallback: bounds the signal wait
        guard let self, let watcher = self.parkWatcher else { return }
        self.parkWatcher = nil
        watcher.resume(returning: false)
      }
    }
  }

  func releaseSave() {
    parked?.resume()
    parked = nil
  }
}
