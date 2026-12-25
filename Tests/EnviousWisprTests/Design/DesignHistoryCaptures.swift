import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import SwiftUI
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprLLM
@testable import EnviousWisprPipeline
@testable import EnviousWisprServices
@testable import EnviousWisprStorage

/// The six History screens for the screen atlas (#4506), drawn offscreen from the real
/// `HistoryContentView`: the empty Dictations tab, the Dictations, Transcripts and Meetings lists,
/// one transcript page and one meeting page. The page area is 858 x 692 pt, what an 1100 pt wide
/// window leaves beside the sidebar, the same settings as `DesignPageCaptures.capturePage`.
///
/// **The data is made up.** People, file names and words are samples written for these pictures
/// (`HistorySampleData`). No capture opens the real History: every store lives in a fresh folder
/// under `TestTemporaryDirectory`, every setting in a `TestDefaults` suite, and both are removed
/// when the capture ends. The recordings are silence encoded into that folder, so the players
/// show a length; nothing plays, records, loads a model, or asks for a permission.
///
/// **Dates.** The day headings read the system clock, which a test cannot set, so the samples are
/// fixed instants in September 2025: over a year old, so a heading always shows its full date with
/// the year and never Today or Yesterday. Times are read in `timeZone`, which this process uses
/// while a capture runs and gives back after. The 12-hour clock follows the Mac's own region
/// setting.
///
/// **What the pictures do not show:** the window frame and sidebar; anything below the first
/// screenful; open menus, hover, selection and rename; a playing recording; search results and
/// filters; the banners above the list; a held, recovered or failed item; a live meeting; the
/// Send button and lines of the note apps, because none is set up here. On the meeting page the
/// AI summary tab is chosen, so the notes the sample also has are behind the Your notes tab. The
/// light picture behind the page is fitted to the page; in the app it spans the whole window.
@MainActor
enum DesignHistoryCaptures {

  private enum Screen: String, CaseIterable {
    case empty, dictations, transcripts, meetings, transcript, meeting
  }

  /// The screens `capture` draws, in the atlas's order.
  static let screens: [String] = Screen.allCases.map(\.rawValue)

  static let size = CGSize(width: SettingsRenderGeometry.pageWidth(window: 1100), height: 692)

  /// The time zone the sample times are read in.
  static let timeZone = TimeZone(identifier: "America/Los_Angeles")!

  /// The capture in progress. A capture sets two process-wide values (the default time zone and
  /// the remembered meeting tab), so a second one waits for the first to put them back.
  private static var last: Task<DesignRenderHarness.Capture, any Error>?

  /// Draws one screen of `screens` to `<name>.png` in `directory`, at backing scale 2.
  static func capture(
    _ screen: String, dark: Bool, name: String, into directory: URL
  ) async throws -> DesignRenderHarness.Capture {
    guard let screen = Screen(rawValue: screen) else {
      throw DesignRenderHarness.RenderError("\(screen) is not a History screen")
    }
    let previous = last
    let task = Task { @MainActor in
      _ = await previous?.result
      return try await draw(screen, dark: dark, name: name, into: directory)
    }
    last = task
    return try await task.value
  }

  /// Sets both time zones this process reads to `timeZone`, and returns the way back:
  /// `Date.formatted` follows the system's zone (`TZ`), `Calendar.current` follows
  /// `NSTimeZone.default`.
  private static func pinTimeZone() -> () -> Void {
    let variable = getenv("TZ").map { String(cString: $0) }
    let zone = NSTimeZone.default
    setenv("TZ", timeZone.identifier, 1)
    NSTimeZone.resetSystemTimeZone()
    NSTimeZone.default = timeZone
    return {
      if let variable { setenv("TZ", variable, 1) } else { unsetenv("TZ") }
      NSTimeZone.resetSystemTimeZone()
      NSTimeZone.default = zone
    }
  }

  private static func draw(
    _ screen: Screen, dark: Bool, name: String, into directory: URL
  ) async throws -> DesignRenderHarness.Capture {
    #if DEBUG
      let restoreTimeZone = pinTimeZone()
      defer { restoreTimeZone() }
      let nine = HistorySampleData.date("2025-09-10T09:05:00-07:00")
      let clock = nine.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())
      let hour = Calendar.current.component(.hour, from: nine)
      guard clock.hasPrefix("09:05"), hour == 9 else {
        throw DesignRenderHarness.RenderError(
          "\(name): the time zone is not pinned (\(clock), hour \(hour))")
      }

      let world = try World()
      let drawn: Result<DesignRenderHarness.Capture, any Error>
      do {
        try await world.fill(isEmpty: screen == .empty)
        drawn = .success(
          try await photograph(screen, of: world, dark: dark, name: name, into: directory))
      } catch {
        drawn = .failure(error)
      }
      await world.close()
      return try drawn.get()
    #else
      throw DesignRenderHarness.RenderError("the History fixtures exist only in Debug builds")
    #endif
  }
}

#if DEBUG
  extension DesignHistoryCaptures {

    // MARK: - The picture

    private static func photograph(
      _ screen: Screen, of world: World, dark: Bool, name: String, into directory: URL
    ) async throws -> DesignRenderHarness.Capture {
      let browser = world.history.browser
      let tab: HistoryTab
      var open: HistoryItemID?
      switch screen {
      case .empty, .dictations: tab = .dictations
      case .transcripts: tab = .transcripts
      case .meetings: tab = .meetings
      case .transcript:
        tab = .transcripts
        open = .transcript(HistorySampleData.openTranscript.id)
      case .meeting:
        tab = .meetings
        open = .meeting(HistorySampleData.openMeeting.id)
      }
      browser.selectHistoryTab(tab)
      if let open {
        var state = browser.requestedHistoryState(for: tab)
        state.openItemID = open
        browser.setHistoryState(state, for: tab)
      }
      // The page opens on the tab last chosen in this run; the summary is the one most people read.
      let pane = RememberedMeetingPane.shared.pane
      RememberedMeetingPane.shared.pane = .summary
      defer { RememberedMeetingPane.shared.pane = pane }

      let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      let host = NSHostingView(
        rootView: world.page
          .environment(\.locale, Locale(identifier: "en_US"))
          .environment(\.timeZone, timeZone)
          .environment(\.enviousButtonShape, .roundedRect)
          .environment(\.holdsAnimatedMarksStill, true)
          .transaction { $0.disablesAnimations = true }
          .frame(width: size.width, height: size.height)
          // One light picture behind the list and the bar above it, as the app's window has.
          .sunlitSurfaceRoot())
      host.appearance = appearance
      host.frame = CGRect(origin: .zero, size: size)
      let window = NSWindow(
        contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.appearance = appearance
      window.contentView = host
      defer {
        window.contentView = nil
        window.close()
      }
      try await finish(screen, of: world, host: host, window: window, name: name)
      return try DesignRenderHarness.writePNG(of: host, size: size, name: name, into: directory)
    }

    /// Waits until the screen has its data, shows no spinner, and draws the same picture ten times
    /// in a row: the rows, the players and the summary each arrive from their own background read.
    private static func finish(
      _ screen: Screen, of world: World, host: NSView, window: NSWindow, name: String
    ) async throws {
      var missing = "nothing was read"
      var picture: Data?
      var same = 0
      let isFinished = await settleUntilObserved(deadline: .seconds(30)) {
        DesignPageCaptures.settle(host, window)
        if let problem = world.problem(on: screen.rawValue, in: host) {
          missing = problem
          picture = nil
          same = 0
        } else {
          missing = "the picture kept changing"
          let now = pixels(of: host)
          same = now != nil && now == picture ? same + 1 : 0
          picture = now
        }
        // settle: the views' own background reads need turns between two looks.
        try? await Task.sleep(for: .milliseconds(20))
        return same >= 10
      }
      guard isFinished else {
        throw DesignRenderHarness.RenderError("\(name): the screen never finished (\(missing))")
      }
    }

    private static func pixels(of host: NSView) -> Data? {
      guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
      host.cacheDisplay(in: host.bounds, to: rep)
      return rep.bitmapData.map { Data(bytes: $0, count: rep.bytesPerRow * rep.pixelsHigh) }
    }

    // MARK: - The page's owners

    /// History and everything its views read, over sample files in temporary folders. The doubles
    /// are the ones the App tests use; none can reach the microphone, a model, the network, the
    /// clipboard or another app.
    @MainActor
    private final class World {
      /// `transcripts`, `catalog`, `recordings`, `originals` and `keys` (never written) are here.
      private let root = TestTemporaryDirectory.url.appending(
        path: "DesignHistoryCaptures-\(UUID().uuidString)", directoryHint: .isDirectory)
      private let suites = ["settings", "permissions"].map {
        "ew.designHistory.\($0).\(UUID().uuidString)"
      }
      private let defaults: [UserDefaults]
      private let store: TranscriptStore
      /// Its meetings live in its own temporary folder, `meetings.root`.
      private let meetings: MeetingCoordinatorTests.Harness
      private let catalog: HistoryCatalogSession
      private let arbiter = PlaybackArbiter()
      private let transcriber = ImportedTranscriberRig()
      private let setup = PolishSetupLeaveGuardTests.World()
      let history: TranscriptCoordinator
      private(set) var page = AnyView(EmptyView())

      init() throws {
        defaults = try suites.map { try #require(TestDefaults.suite($0)) }
        let changes = HistorySourceChanges()
        store = TranscriptStore(
          directory: root.appending(path: "transcripts"), historyChanges: changes)
        meetings = try MeetingCoordinatorTests.Harness()
        catalog = HistoryCatalogSession(
          changes: changes, sources: store.historyCatalogSources(meetings: meetings.store),
          directory: root.appending(path: "catalog"))
        history = TranscriptCoordinator(
          store: store,
          recordingArchive: RecordingArchive(directory: root.appending(path: "recordings")))
        history.catalogSession = catalog
        history.recordings?.arbiter = arbiter
        meetings.coordinator.playbackArbiter = arbiter
        // As `MeetingWiring` joins the two owners.
        let coordinator = meetings.coordinator
        let history = history
        history.meetingRecord = { coordinator.record(id: $0) }
        history.browser.meetingNotes = { coordinator.documents.notes($0) }
        history.browser.meetingHistoryDrafts = { coordinator.documents.historyDrafts }
        history.browser.meetingInvited = { coordinator.documents.invitedSearchTerms($0) }
        history.meetingPresenter.meetingInfo = {
          MeetingWiring.historyInfo(coordinator, meetingID: $0)
        }
        coordinator.summaryReferences = MeetingSummaryReferenceValidator(
          dependencies: .init(
            storedDocument: { coordinator.documents.summaryReferences($0) },
            savedSummary: { coordinator.documents.manifest($0)?.summary },
            shownSummary: { coordinator.documents.summary($0) },
            isOutOfDate: { _ in false },
            sources: { MeetingWiring.referenceSources(coordinator, history, meetingID: $0) }))
      }

      /// Saves the samples, then reads them back the way the app does at launch.
      func fill(isEmpty: Bool) async throws {
        if !isEmpty {
          let originals = root.appending(path: "originals")
          try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
          for row in HistorySampleData.dictations { try store.save(row) }
          for row in HistorySampleData.transcripts {
            try store.save(try await linked(row, in: originals))
          }
          for sample in HistorySampleData.meetings { try save(sample) }
        }
        let recordings = try #require(history.recordings)
        recordings.start()
        await recordings.waitForStartup()
        if !isEmpty {
          for row in HistorySampleData.dictations {
            let outcome = await recordings.record(
              rowID: row.id, samples: HistorySampleData.silence(seconds: row.duration), timing: nil)
            try #require(outcome == .stored, "a sample recording was not kept: \(outcome)")
          }
        }
        history.startHistoryCatalog()
        await catalog.waitForIndexingForTesting()
        let coordinator = meetings.coordinator
        coordinator.launch()
        for sample in isEmpty ? [] : HistorySampleData.meetings {
          let isListed = await settleUntilObserved { coordinator.record(id: sample.id) != nil }
          try #require(isListed, "\(sample.title) was not listed")
          let isLoaded = await coordinator.documents.load(sample.id)
          try #require(isLoaded, "\(sample.title): its notes and summary did not load")
        }
        page = try makePage()
      }

      /// `row` with a silent original file of its own length, linked as an import links it.
      private func linked(_ row: Transcript, in folder: URL) async throws -> Transcript {
        let file = folder.appending(path: try #require(row.importedFileName))
        _ = try SpeechAudioEncoder.encode(
          samples: HistorySampleData.silence(seconds: row.duration), purpose: .dictation, to: file)
        let identity = try await ImportedSourceFingerprint.read(url: file)
        return row.withSource(
          bookmark: try ImportedSourceIO.live.makeBookmark(file), fingerprint: identity.fingerprint)
      }

      private func save(_ sample: HistorySampleData.Meeting) throws {
        try store.save(sample.row)
        try meetings.store.create(sample.record)
        try meetings.store.save(sample.record)
        _ = try meetings.store.saveNotes(sample.notes, revision: 1, meeting: sample.id)
        let inputs = SummaryInputs(
          transcriptSHA256: MeetingDocumentHash.sha256(sample.row.text), notesRevision: 1,
          speakerNamesSHA256: MeetingDocumentHash.sha256("sample"),
          promptVersion: MeetingSummaryReferences.promptVersion,
          providerID: LLMProvider.egOne.rawValue,
          configurationSHA256: MeetingDocumentHash.sha256("sample"),
          transcriptAttemptID: sample.row.meetingTranscriptAttemptID)
        let summary = MeetingSummaryReferences.strippingTags(sample.taggedSummary)
        _ = try meetings.store.saveSummary(
          summary, origin: .generated, inputs: inputs, writer: .model, meeting: sample.id)
        let document = try #require(
          MeetingSummaryReferences.document(
            taggedSummary: sample.taggedSummary, summary: summary,
            sources: MeetingSummaryReferenceSources(
              turns: MeetingSummaryReferences.turnSources(
                text: sample.row.text, turns: sample.row.turns ?? [],
                speakerNames: sample.row.speakerNames ?? [:], echoTurnIDs: [], showEcho: false),
              notes: []),
            inputs: inputs))
        try meetings.store.saveSummaryReferences(
          try MeetingSummaryReferences.encode(document), meeting: sample.id)
      }

      private func makePage() throws -> AnyView {
        let settings = SettingsManager(defaults: defaults[0])
        let permissions = PermissionsService(
          accessibilityReader: { true }, microphoneReader: { .authorized },
          openMicrophoneSettings: { _ in }, calendarReader: { .notAsked },
          initialSnapshot: PermissionsService.Snapshot(
            microphoneStatus: .authorized, accessibilityGranted: true),
          selfHeal: nil, flagStore: defaults[1])
        let audio = RouterTestAudioCapture()
        let asr = RouterTestASRManager()
        let keys = KeychainManager(
          backend: .legacyFiles,
          legacyStore: FileLegacyKeyStore(storageDirectory: root.appending(path: "keys")))
        let recording = LiveRecordingState(
          drivers: DictationDriverRoster(
            parakeet: DictationRuntimeFixtures.makeParakeetDriver(
              audioCapture: audio, asrManager: asr, store: store, keychainManager: keys),
            whisper: DictationRuntimeFixtures.makeWhisperPipeline(
              audioCapture: audio, store: store, keychainManager: keys)),
          audioCapture: audio, asrManager: asr)
        let desktop = RecordingDesktopPresentationEffects()
        let sources = ImportedSources(coordinator: history, arbiter: arbiter)
        let monitor = PolishSetupMonitor(
          readInputs: { [setup] in setup.inputs }, reportPrompt: { _ in })
        let rig = transcriber
        let frozen: @MainActor (ASRBackendType) -> ImportedFileTranscriber.FrozenRun = { backend in
          .init(
            settings: rig.snapshot(backend),
            configuration: .init(
              polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
              ollamaModel: nil, polishModel: "eg-1", backendType: backend))
        }
        let repolish = HistoryRepolishRunner(
          // The built-in polish, so the menus that offer another version are on, as on a Mac with it.
          choices: { _ in [HistoryPolishChoice(provider: .egOne, model: "eg-1")] },
          admission: .live(lease: rig.lease, as: .fileImport),
          freeze: { backend, _, _ in frozen(backend) },
          cleanup: .init(
            freeze: { selection, _ in frozen(selection.backendType) },
            prepareLocalPolish: { _ in false }, processParts: { _, _, _ in }, release: {}),
          polishDictation: { _, _ in nil }, meetingInfo: { _ in nil }, ollamaModelUsed: { _ in })
        let paste = HistoryPaste(
          effects: .init(
            hide: {}, checkAccessibilityGranted: { _ in .value(true) },
            confirmation: .init(
              frontmost: { nil }, isTerminated: { _ in true }, activate: { _ in false },
              sleep: { _ in }, now: { ContinuousClock.now }),
            restoreClipboard: { true }, markTransient: { false },
            manualPaste: { _, _, _, _, _ in .dispatched }))
        let start = MeetingStartFlow(
          dependencies: .init(
            isSetUp: { true }, captureCallSound: { true }, isExplained: { true },
            markExplained: {}, canStart: { true }, start: { _, _, _ in .notIdle },
            microphoneNeedsAsking: { false }, requestMicrophone: {}, showMeetingPage: {}))
        return AnyView(
          HistoryContentView()
            .environment(settings).environment(permissions).environment(recording)
            .environment(history).environment(meetings.coordinator).environment(sources)
            .environment(
              TranscriptRetranscription(
                history: history, sources: sources, transcriber: rig.makeTranscriber(),
                models: { [] })
            )
            .environment(
              ImportedModelCatalog(
                offers: [], parakeetSelections: { [] }, fileSelection: { _ in nil })
            )
            .environment(repolish).environment(paste).environment(start)
            .environment(monitor).environment(SummarySetupMonitorHolder(monitor: monitor))
            .environment(NavigationCoordinator())
            .environment(
              AppWindowCoordinator(
                application: desktop, showInDock: { true }, isOnboardingComplete: { true })
            )
            .environment(PreviousApplicationTracker())
            .environment(HistoryMenuPresenter(panels: desktop))
            .environment(
              HistoryAudioExport(
                effects: .init(chooseURL: { _ in nil }, reveal: { _ in }, notify: { _, _ in }))))
      }

      /// Why `screen` is not ready to photograph yet, or nil.
      func problem(on screen: String, in host: NSView) -> String? {
        guard catalog.status == .ready, !catalog.showsUpdating else { return "History is updating" }
        if Self.views(NSProgressIndicator.self, in: host).contains(where: {
          !$0.isHiddenOrHasHiddenAncestor
        }) {
          return "a spinner shows"
        }
        // Items plus their day headings: 7 dictations over 2 days, 3 transcripts and 3 meetings
        // on 3 days each.
        let rows = ["dictations": 9, "transcripts": 6, "meetings": 6]
        if let expected = rows[screen] {
          let shown = Self.views(NSTableView.self, in: host).map(\.numberOfRows).max() ?? 0
          if shown != expected { return "\(shown) of \(expected) list rows" }
        }
        return nil
      }

      private static func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
      }

      /// Stops the background readers, then removes every folder and setting this world made.
      func close() async {
        page = AnyView(EmptyView())
        let isClosed = await catalog.closeForTesting()
        #expect(isClosed, "the sample catalog did not close")
        for (name, suite) in zip(suites, defaults) { suite.removePersistentDomain(forName: name) }
        for folder in [root, meetings.root] {
          try? FileManager.default.removeItem(at: folder)
          #expect(
            !FileManager.default.fileExists(atPath: folder.path), "\(folder.path) was left behind")
        }
      }
    }
  }
#endif

// MARK: - Sample data

/// Made-up people and words. Every time is written in Pacific time
/// (`DesignHistoryCaptures.timeZone`).
private enum HistorySampleData {

  static func date(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

  static func silence(seconds: TimeInterval) -> [Float] {
    [Float](repeating: 0, count: Int(seconds * SpeechAudioEncoder.sampleRate))
  }

  private static func id(_ number: Int) -> UUID {
    UUID(uuidString: String(format: "4506A71A-0000-0000-0000-%012d", number))!
  }

  // MARK: Dictations

  static let dictations: [Transcript] = [
    dictation(
      101, "2025-09-10T16:42:00-07:00", app: "com.apple.mail", seconds: 11,
      said:
        "hi daniel thanks for sending the draft over i read it this morning and it looks good to me can we go through the last section on thursday",
      polished:
        "Hi Daniel, thanks for sending the draft over. I read it this morning and it looks good to me. Can we go through the last section on Thursday?"
    ),
    dictation(
      102, "2025-09-10T14:15:00-07:00", app: "com.apple.Notes", seconds: 52,
      said:
        "ideas for the garden project first we clear the two beds by the fence and move the old planter to the shed then we lay the new path before the rain starts so nobody has to walk through mud priya offered to bring her wheelbarrow on saturday and maya can pick up the gravel on the way we still need to decide where the water barrel goes near the gate is easier to fill but by the shed it gets more shade in the summer last thing is the sign for the gate and i would like the children to paint it",
      polished:
        "Ideas for the garden project. First, we clear the two beds by the fence and move the old planter to the shed. Then we lay the new path before the rain starts, so nobody has to walk through mud. Priya offered to bring her wheelbarrow on Saturday, and Maya can pick up the gravel on the way. We still need to decide where the water barrel goes. Near the gate is easier to fill, but by the shed it gets more shade in the summer. The last thing is the sign for the gate, and I would like the children to paint it."
    ),
    dictation(
      103, "2025-09-10T11:03:00-07:00", app: "com.apple.MobileSMS", seconds: 5,
      said: "Running ten minutes late. Go ahead and order, and I'll have the soup."),
    dictation(
      104, "2025-09-09T17:27:00-07:00", app: "com.apple.mail", seconds: 9,
      said: "hello maya the room is booked for friday at three i also asked for a second screen",
      polished:
        "Hello Maya, the room is booked for Friday at three. I also asked for a second screen."),
    dictation(
      105, "2025-09-09T13:48:00-07:00", app: "com.apple.Notes", seconds: 8,
      said: "Shopping for dinner: rice, two limes, coriander, a tin of coconut milk and ginger."),
    dictation(
      106, "2025-09-09T09:06:00-07:00", app: "com.apple.MobileSMS", seconds: 4,
      said: "Good morning, Priya. See you at the station at nine."),
    dictation(
      107, "2025-09-09T08:31:00-07:00", app: "com.apple.Notes", seconds: 6,
      said: "Remember to water the tomatoes and call the plumber before lunch."),
  ]

  private static func dictation(
    _ number: Int, _ time: String, app: String, seconds: TimeInterval, said: String,
    polished: String? = nil
  ) -> Transcript {
    Transcript(
      id: id(number), text: said, polishedText: polished ?? said, language: "en",
      duration: seconds, createdAt: date(time), llmProvider: LLMProvider.egOne.rawValue,
      llmModel: "eg-1", metrics: ExecutionMetrics(targetApp: app))
  }

  // MARK: Transcripts of files

  static let openTranscript: Transcript = {
    let people = ["S1": "Maya", "S2": "Daniel"]
    let spoken = [
      Line(
        "S1", 2, "Thanks for making time today. Can you tell me how the book club started?",
        heard: "Thanks for making time today. Um, can you tell me how the book club started?"),
      Line(
        "S2", 11,
        "Sure. It began with four neighbors and one very long novel. We met in my kitchen because it was the only room with enough chairs.",
        heard:
          "Sure. So it, it began with four neighbors and one very long novel. We met in my kitchen because it was the only room with enough chairs."
      ),
      Line("S1", 32, "And how many people come along now?"),
      Line(
        "S2", 37,
        "About twenty. We moved to the library in the spring, and they let us use the big table on the first Tuesday of the month."
      ),
      Line("S1", 58, "How do you choose what to read next?"),
      Line(
        "S2", 64,
        "Everybody writes one title on a slip of paper and we draw from a bowl. If the book is too long, we give it two months."
      ),
      Line("S1", 88, "Has a draw ever gone badly?"),
      Line(
        "S2", 93,
        "Once. We drew the same cookbook twice. In the end we cooked from it, and that was the best evening of the year."
      ),
      Line("S1", 118, "What would you tell somebody who wants to start a club?"),
      Line(
        "S2", 125,
        "Keep it small at first, pick a fixed day, and always have something to eat. People come for the book and stay for the cake."
      ),
    ]
    let (text, turns) = conversation(spoken, endingAt: 148, isCleaned: true)
    return file(
      201, "Book club interview.m4a", "2025-09-10T15:20:00-07:00", seconds: 148, heard: text,
      cleaned: spoken.map(\.words).joined(separator: "\n\n"), speakers: .labeled(count: 2),
      names: people, turns: turns)
  }()

  static let transcripts: [Transcript] = [
    openTranscript,
    file(
      202, "Lake walk.m4a", "2025-09-08T10:12:00-07:00", seconds: 74,
      heard:
        "The path around the lake is open again. Um, start at the car park, keep the water on your left, and allow about two hours. There is a cafe at the halfway point, but it closes at four.",
      cleaned:
        "The path around the lake is open again. Start at the car park, keep the water on your left, and allow about two hours. There is a cafe at the halfway point, but it closes at four."
    ),
    file(
      203, "Cooking class.m4a", "2025-09-05T18:40:00-07:00", seconds: 96,
      heard:
        "Tonight we are making a, a simple tomato soup. Roast the tomatoes first, because it makes them sweeter. Then add stock, a little cream, and plenty of black pepper.",
      cleaned:
        "Tonight we are making a simple tomato soup. Roast the tomatoes first, because it makes them sweeter. Then add stock, a little cream, and plenty of black pepper."
    ),
  ]

  private static func file(
    _ number: Int, _ name: String, _ time: String, seconds: TimeInterval, heard: String,
    cleaned: String, speakers: TranscriptSpeakerAnalysis = .single,
    names: [String: String]? = nil, turns: [Turn]? = nil
  ) -> Transcript {
    Transcript(
      id: id(number), text: heard, polishedText: cleaned, language: "en", duration: seconds,
      createdAt: date(time), llmProvider: LLMProvider.egOne.rawValue, llmModel: "eg-1",
      importedFileName: name, speakerAnalysis: speakers, speakerNames: names, turns: turns,
      importAttemptID: id(number + 10))
  }

  // MARK: Meetings

  struct Meeting {
    let record: MeetingRecord
    let row: Transcript
    let notes: MeetingNotesDocument
    /// The summary with the tag of the line each item came from (`[T3]`), as a model writes it.
    let taggedSummary: String
    var id: UUID { record.id }
    var title: String { record.title ?? "" }
  }

  static let openMeeting = meeting(
    301, "Community garden planning", "2025-09-10T10:00:00-07:00", seconds: 1_122,
    people: ["mic:you": "You", "sys:S1": "Daniel", "sys:S2": "Priya"],
    lines: [
      Line("mic:you", 4, "Good morning, both. Shall we start with the opening day?"),
      Line("sys:S1", 12, "Yes. The first Saturday in October is free, and the hall is free too."),
      Line("sys:S2", 26, "We open on the first Saturday in October."),
      Line("mic:you", 34, "Great. What is still missing before then?"),
      Line(
        "sys:S2", 41, "The path is not finished. I can lay the gravel if someone picks it up."),
      Line("sys:S1", 58, "I will pick up the gravel on Friday."),
      Line("mic:you", 66, "Then I will ask the school about the sign."),
      Line("sys:S2", 1_104, "Perfect. That is everything from me."),
    ],
    notes: [
      MeetingNoteBlock(id: id(341), startedAtMs: 14_000, text: "Opening day: first Saturday"),
      MeetingNoteBlock(
        id: id(342), startedAtMs: 69_000, kind: .task, text: "Ask the school about the sign"),
    ],
    summary: """
      ## Overview
      You, Daniel and Priya planned the opening of the community garden and shared the last jobs.

      ## Decisions
      - We open on the first Saturday in October. [T3]

      ## Action items
      - Daniel: I will pick up the gravel on Friday. [T6]
      - You: ask the school about the sign. [T7]
      """)

  static let meetings: [Meeting] = [
    openMeeting,
    meeting(
      302, "Kitchen renovation", "2025-09-09T14:30:00-07:00", seconds: 1_935,
      people: ["mic:you": "You", "sys:S1": "Maya"],
      lines: [
        Line("mic:you", 5, "Did the new cupboards arrive?"),
        Line("sys:S1", 10, "They arrived this morning, and the doors fit."),
      ],
      notes: [
        MeetingNoteBlock(id: id(343), startedAtMs: 12_000, text: "Cupboards are here")
      ],
      summary: """
        ## Overview
        The cupboards arrived and the doors fit. Maya will send the final paint color this week.
        """),
    meeting(
      303, "Weekly catch-up", "2025-09-08T09:15:00-07:00", seconds: 868,
      people: ["mic:you": "You", "sys:S1": "Daniel", "sys:S2": "Maya", "sys:S3": "Priya"],
      lines: [
        Line("mic:you", 3, "What does everyone have this week?"),
        Line("sys:S1", 9, "I am writing the guide for new members."),
        Line("sys:S2", 17, "I am away on Thursday."),
        Line("sys:S3", 22, "I will cover Thursday."),
      ],
      notes: [
        MeetingNoteBlock(id: id(344), startedAtMs: 18_000, text: "Maya is away on Thursday")
      ],
      summary: """
        ## Overview
        Daniel is writing the guide for new members. Maya is away on Thursday and Priya covers.
        """),
  ]

  private static func meeting(
    _ number: Int, _ title: String, _ time: String, seconds: Int, people: [String: String],
    lines: [Line], notes: [MeetingNoteBlock], summary: String
  ) -> Meeting {
    let start = date(time)
    let attempt = id(number + 10)
    var record = MeetingRecord(
      id: id(number), transcriptID: id(number + 20), title: title, createdAt: start,
      engine: .parakeet, trackStatus: [.microphone: .captured, .callSound: .captured])
    record.commitAttempt(
      MeetingResolvedAttempt(
        attemptID: attempt, requestedEngine: .parakeet, resolvedEngine: .parakeet,
        effectiveLanguage: "en", modelIdentity: nil, fallbackReason: nil))
    record.state = .ready
    record.endedAt = start.addingTimeInterval(TimeInterval(seconds))
    let frames = seconds * Int(MeetingAudioFormat.sampleRate)
    record.segments = [
      .microphone: [
        .init(index: 1, fileName: "mic-00001-s000000000.caf", startMs: 0, frameCount: frames)
      ],
      .callSound: [
        .init(index: 1, fileName: "call-00001-s000000000.caf", startMs: 0, frameCount: frames)
      ],
    ]
    record.speakerOutcomes = [.microphone: .single, .callSound: .labeled]
    let (text, turns) = conversation(lines, endingAt: seconds)
    let row = Transcript(
      id: record.transcriptID, text: text, language: "en", duration: TimeInterval(seconds),
      createdAt: start, speakerAnalysis: .labeled(count: people.count), speakerNames: people,
      turns: turns, meetingID: record.id, meetingTranscriptAttemptID: attempt)
    return Meeting(
      record: record, row: row, notes: MeetingNotesDocument(blocks: notes), taggedSummary: summary)
  }

  // MARK: Conversations

  private struct Line {
    let speaker: String
    let second: Int
    let words: String
    /// What the speech engine heard, when the cleanup changed it.
    let heard: String

    init(_ speaker: String, _ second: Int, _ words: String, heard: String? = nil) {
      self.speaker = speaker
      self.second = second
      self.words = words
      self.heard = heard ?? words
    }
  }

  /// The transcript text and its turns: each line starts at its second and ends where the next
  /// one starts, and its range counts UTF-16 units of the text, as the app stores them.
  /// `isCleaned` also stores the cleaned words of each turn, as Transcribe a File does.
  private static func conversation(
    _ lines: [Line], endingAt end: Int, isCleaned: Bool = false
  ) -> (String, [Turn]) {
    var text = ""
    var turns: [Turn] = []
    for (index, line) in lines.enumerated() {
      if !text.isEmpty { text += "\n" }
      let start = text.utf16.count
      text += line.heard
      let next = index + 1 < lines.count ? lines[index + 1].second : end
      turns.append(
        Turn(
          id: "turn-\(index)", speakerId: line.speaker, startMs: line.second * 1000,
          endMs: next * 1000, originalTextRange: start..<text.utf16.count,
          processedText: isCleaned ? line.words : nil, wasPolished: true, granularity: .segment))
    }
    return (text, turns)
  }
}

// MARK: - Suite

/// Draws every History screen once in light and once in dark, for a person to look at. Off by
/// default, like the atlas it feeds:
///
///     TEST_RUNNER_EW_RENDER_ATLAS=1 scripts/xcode-test.sh --host local \
///       --filter EnviousWisprTests/DesignHistoryCapturesTests
@MainActor
@Suite(.tags(.harnessContract))
struct DesignHistoryCapturesTests {

  init() { _ = NSApplication.shared }

  @Test(
    "every History screen draws in light and dark", .enabled(if: DesignAtlasRender.enabled))
  func drawEveryScreen() async throws {
    let folder = RepoRoot.url.appending(
      path:
        "build/design-render/history-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
    )
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for screen in DesignHistoryCaptures.screens {
      for dark in [false, true] {
        let capture = try await DesignHistoryCaptures.capture(
          screen, dark: dark, name: "history-\(screen)-\(dark ? "dark" : "light")", into: folder)
        print("HISTORY-CAPTURE \(capture.url.path)")
      }
    }
    let made = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    #expect(made.count == DesignHistoryCaptures.screens.count * 2, "\(made.sorted())")
  }
}
