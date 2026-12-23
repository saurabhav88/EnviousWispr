import AppKit
import EnviousWisprASR
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprLocalPolish
@testable import EnviousWisprModelDelivery
@testable import EnviousWisprStorage

/// Photographs every Transcribe a File page (#5613) in light and dark at the window sizes the
/// design was approved for, so a page can be compared with its approved picture without running
/// the app. An instrument, not a check of the real app: no model, network, History or Keychain.
///
///     TEST_RUNNER_EW_RENDER_FILE_PAGES=1 scripts/xcode-test.sh --host local \
///       --filter EnviousWisprTests/TranscribeFilePageRender
///
/// `TEST_RUNNER_EW_RENDER_FILE_SCENES=setup,done` limits the scenes. The run prints the folder,
/// `build/file-pages/run-*`.
@MainActor
@Suite("Transcribe a File page pictures", .tags(.harnessContract))
struct TranscribeFilePageRender {
  init() { _ = NSApplication.shared }

  nonisolated static let environment = ProcessInfo.processInfo.environment
  nonisolated static let enabled = environment["EW_RENDER_FILE_PAGES"] == "1"

  enum Scene: String, CaseIterable {
    case first, setup, setupAudio, speech, polish, polishRemoving
    case transcribing, cleaning, cleaningOne, done, noSpeech
  }

  /// The page area of a 1440x840 window, of the window as it first opens (1100x760), of an
  /// 820x620 one, of a half screen one (756x850) and of the smallest (750x400).
  static let sizes: [(name: String, size: CGSize)] = [
    ("wide", CGSize(width: 1198, height: 773)), ("open", CGSize(width: 858, height: 693)),
    ("default", CGSize(width: 578, height: 553)), ("half", CGSize(width: 514, height: 783)),
    ("small", CGSize(width: 508, height: 333)),
  ]

  @Test("photograph the pages", .enabled(if: enabled), .timeLimit(.minutes(5)))
  func photograph() async throws {
    let wanted = Self.environment["EW_RENDER_FILE_SCENES"].map {
      Set($0.split(separator: ",").map(String.init))
    }
    let folder = RepoRoot.url.appending(
      path: "build/file-pages/run-\(Int(Date().timeIntervalSince1970))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for scene in Scene.allCases where wanted?.contains(scene.rawValue) ?? true {
      let coordinator = try await Self.coordinator(in: scene)
      defer { coordinator.stop() }
      for (name, size) in Self.sizes {
        for dark in [false, true] {
          // Closing the page behind the last picture was a Cancel.
          if scene == .speech { coordinator.openSetupPage(.speechModel) }
          try await Self.photograph(
            coordinator, size: size, dark: dark,
            name: "\(scene.rawValue)-\(name)-\(dark ? "dark" : "light")", into: folder)
        }
      }
    }
    print("FILE PAGES -> \(folder.path)")
  }

  /// The pop-ups and the cards under the menu bar icon, at their own size.
  @Test("photograph the pop-ups and cards", .enabled(if: enabled))
  func photographPopups() throws {
    let folder = RepoRoot.url.appending(
      path: "build/file-pages/popups-\(Int(Date().timeIntervalSince1970))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    func problem(
      _ rejection: FileImportCoordinator.FileImportRejection, words: Bool = false
    ) -> FileProblem {
      FileProblem(
        rejection: rejection, hasAudio: rejection != .cannotRead && !words, hasWords: words,
        modelName: "Cohere Large", downloadSize: "2.1 GB",
        fileName: "City council meeting.mp4", fileLength: "1 hr 3 min")
    }
    let problems: [(String, FileProblem)] = [
      ("noSpeech", problem(.noSpeechFound)), ("cannotRead", problem(.cannotRead)),
      ("notInstalled", problem(.engineNotInstalled)),
      ("notReady", problem(.engineNotReady)), ("dictation", problem(.engineBusy(.dictation))),
      ("stillRunning", problem(.engineBusy(.abandonedDecode), words: true)),
      ("wordsSafe", problem(.polisherNotReady, words: true)),
    ]
    let cards: [(String, CallPromptContent)] = [
      ("ready", .fileReady(name: "City council meeting.mp4")),
      ("attention", .fileNeedsAttention(name: String(repeating: "A long file name ", count: 6))),
    ]
    for dark in [false, true] {
      let suffix = dark ? "dark" : "light"
      for (name, problem) in problems {
        try Self.photograph(
          TranscribeFileProblemSheet(
            problem: problem, playback: .init(action: .play, toggle: {}), onAction: { _ in },
            onClose: {}
          ).sunlitSurfaceRoot(), dark: dark, name: "problem-\(name)-\(suffix)", into: folder)
      }
      for (name, content) in cards {
        let model = CallPromptModel()
        model.content = content
        try Self.photograph(
          CallPromptView(model: model, reduceMotionOverride: true), dark: dark,
          name: "card-\(name)-\(suffix)", into: folder)
      }
    }
    print("FILE POPUPS -> \(folder.path)")
  }

  private static func photograph(
    _ view: some View, dark: Bool, name: String, into folder: URL
  ) throws {
    let host = NSHostingView(
      rootView: AnyView(
        view.environment(\.locale, Locale(identifier: "en_US"))
          .environment(\.colorScheme, dark ? .dark : .light)
          .environment(\.enviousButtonShape, .roundedRect)))
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 480, height: 640), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    defer { window.close() }
    host.layoutSubtreeIfNeeded()
    let size = CGSize(
      width: host.fittingSize.width.rounded(.up), height: host.fittingSize.height.rounded(.up))
    window.setContentSize(size)
    DesignPageCaptures.settle(host, window)
    _ = try DesignRenderHarness.writePNG(of: host, size: size, name: name, into: folder)
  }

  private static func photograph(
    _ coordinator: FileImportCoordinator, size: CGSize, dark: Bool, name: String, into folder: URL
  ) async throws {
    let (home, _, meetings) = try SettingsMapRenderingTests.meetingsEnvironment()
    home.settings.llmProvider = .egOne
    // An engine of the file's own, so the page shows the way back to dictation's.
    if name.hasPrefix(Scene.polish.rawValue) { home.settings.fileImportLLMProvider = .egOne }
    let removing =
      name.hasPrefix(Scene.polishRemoving.rawValue)
      ? try removingMiniRuntimes() : nil
    let sizes = EGOneSizeCatalog(
      facts: try JSONDecoder().decode(
        EGOneSizeFacts.self,
        from: Data(
          contentsOf: RepoRoot.url.appending(
            path: "Sources/EnviousWispr/Resources/eg1-size-facts.json"))),
      downloadBytes: [.full: 4_700_000_000, .mini: 2_100_000_000, .micro: 805_000_000])
    let history = TranscriptCoordinator(
      store: TranscriptStore(directory: home.directory.appendingPathComponent("file-history")),
      emitRenameTelemetry: { _ in }, emitTurnsDisplayedTelemetry: {})
    let hook = SettingsMapRenderingTests.CaptureHook(
      size: size, appearance: try #require(NSAppearance(named: dark ? .darkAqua : .aqua)),
      wrap: { view in
        AnyView(
          view.environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.enviousButtonShape, .roundedRect)
            .sunlitBackground(.page, base: .stPageBg).sunlitSurfaceRoot()
            .transaction { $0.disablesAnimations = true })
      },
      capture: { host, window in
        DesignPageCaptures.settle(host, window)
        _ = try DesignRenderHarness.writePNG(of: host, size: size, name: name, into: folder)
      })
    var view = AnyView(
      TranscribeFileView().environment(coordinator)
        .environment(\.egOneSizeCatalog, sizes)
        .environment(ImportedSources(coordinator: history, arbiter: PlaybackArbiter())))
    // The inner environment wins over the harness's runtimes.
    if let removing { view = AnyView(view.environment(removing)) }
    let page = meetings(view)
    _ = try await SettingsMapRenderingTests.$captureHook.withValue(hook) {
      try await SettingsMapRenderingTests.registrations(page)
    }
  }

  /// The Set up page with a chosen video, for the approved-parts sheet (`DesignPartsSheets`).
  static func setUpPage() async throws -> AnyView {
    let (home, _, meetings) = try SettingsMapRenderingTests.meetingsEnvironment()
    home.settings.llmProvider = .egOne
    let history = TranscriptCoordinator(
      store: TranscriptStore(directory: home.directory.appendingPathComponent("file-history")),
      emitRenameTelemetry: { _ in }, emitTurnsDisplayedTelemetry: {})
    return meetings(
      AnyView(
        TranscribeFileView().environment(try await coordinator(in: .setup))
          .environment(ImportedSources(coordinator: history, arbiter: PlaybackArbiter()))))
  }

  /// Mini installed with a Remove that waits for a run, so the page shows "Removing…". The
  /// pin means the delivery is never asked to delete anything.
  private static func removingMiniRuntimes() throws -> LocalPolishRuntimeSet {
    let suite = "file-pages-removing-\(UUID().uuidString)"
    let defaults = try #require(TestDefaults.suite(suite))
    let folder = TestTemporaryDirectory.url
      .appendingPathComponent("file-pages-removing-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let delivery = EGOneDeliveryAdapter(
      controller: ModelDeliveryController(defaults: TestDefaults.suite(suite)!),
      registration: try EGOneDeliveryAdapterMappingTests.shardedFixtureRegistration(
        install: folder, metadata: folder),
      version: nil, defaults: defaults)
    let mini = LocalPolishRuntime(
      manifest: nil, serverBinaryURL: nil, delivery: delivery, engine: TestLocalPolishEngine(),
      defaults: defaults, modelID: .egOne(.mini))
    mini.isPinnedInFlight = { true }
    mini.removeModel()
    let runtimes = LocalPolishRuntimeSet(
      egOne: LocalPolishExactModelTests.runtime(.egOne(.full), defaults: defaults),
      s1Mini: LocalPolishExactModelTests.runtime(.s1Mini, defaults: defaults),
      additional: [
        mini, LocalPolishExactModelTests.runtime(.egOne(.micro), defaults: defaults),
      ])
    runtimes.runtime(for: .egOne(.full))?.applyInstallStateForTesting(.installed(version: "1.3"))
    return runtimes
  }

  // MARK: - The scenes

  nonisolated private static let seconds = 3_808.0
  nonisolated private static let speakers = ["1", "2", "3", "4", "5"]

  private static func coordinator(in scene: Scene) async throws -> FileImportCoordinator {
    let isVideo = scene != .setupAudio
    let samples = (0..<960_000).map { index -> Float in
      let slow = sin(Double(index) / 9_000) * sin(Double(index) / 47_000)
      return Float(0.04 + 0.5 * abs(slow)) * (index.isMultiple(of: 2) ? 1 : -1)
    }
    let words = Self.words()
    // The real History on a temporary folder: Done reads the speaker turns from its row.
    let history = TranscriptCoordinator(
      store: TranscriptStore(
        directory: TestTemporaryDirectory.url.appendingPathComponent(
          "ew-5613-pages-\(UUID().uuidString)", isDirectory: true)))
    let coordinator = FileImportCoordinator(
      decode: { _ in
        AudioFileDecoder.Decoded(
          samples: samples, seconds: seconds, byteCount: 210_900_000, codec: "AAC",
          sampleRate: 44_100, channelCount: 2)
      },
      readStill: { _ in isVideo ? Self.still() : nil },
      transcribe: { _, _, progress, _ in
        if scene == .noSpeech {
          return ASRResult(
            text: "", language: "en", duration: seconds, processingTime: 1, backendType: .parakeet)
        }
        if scene == .transcribing {
          progress(0.38)
          // settle: held until the scene ends; Stop cancels it.
          try await Task.sleep(for: .seconds(600))
        }
        return ASRResult(
          text: words.text, language: "en", duration: seconds, processingTime: 1,
          backendType: .parakeet, wordTimings: words.timings,
          wordTimingCoverage: .init(timed: words.timings.count, total: words.timings.count))
      },
      speakerLabeler: { _, _ in
        // One voice: the Working page's bars wear the logo's colors.
        scene == .cleaningOne
          ? .single(segments: []) : .labeled(count: speakers.count, segments: words.segments)
      },
      engineAdmission: .live(lease: EngineLease(), as: .fileImport),
      beginRun: { _ in
        .init(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne, ollamaModel: nil,
          polishModel: "eg-1", backendType: .parakeet)
      },
      saveToHistory: { try await history.saveAndShow($0) },
      updateHistoryRow: { try await history.updateExistingRow($0) },
      mergeSpeakerFields: { id, _, analysis, turns in
        try await history.mergeSpeakerFields(id: id, analysis: analysis, turns: turns)
      },
      currentHistoryRow: { history.currentRow(id: $0) },
      historyRowExists: { history.hasRow(id: $0) },
      processParts: { pieces, _, emit in
        for (index, piece) in pieces.enumerated() {
          if scene == .cleaning || scene == .cleaningOne, index == pieces.count / 3 {
            // settle: held until the scene ends; Stop cancels it.
            try await Task.sleep(for: .seconds(600))
          }
          let clean = piece.replacingOccurrences(of: "um, ", with: "")
          guard emit(index, .init(text: piece, polishedText: clean)) else { return }
        }
      })
    guard scene != .first else { return coordinator }

    let name = isVideo ? "City council meeting.mp4" : "Interview with the team.m4a"
    coordinator.choose(url: URL(fileURLWithPath: "/fixture/\(name)"))
    try await wait(coordinator, "the file is ready") {
      $0.step == .setUp && $0.preview?.levels.isEmpty == false
        && (!isVideo || $0.preview?.still != nil)
    }
    switch scene {
    case .first, .setup, .setupAudio: break
    case .speech: coordinator.openSetupPage(.speechModel)
    case .polish, .polishRemoving: coordinator.openSetupPage(.polish)
    case .transcribing:
      coordinator.start()
      try await wait(coordinator, "part of the file is transcribed") {
        $0.transcribingFraction != nil
      }
    case .cleaning:
      coordinator.start()
      try await wait(coordinator, "some sections are clean") {
        $0.speakerSpansForDisplay != nil && $0.parts.count > 3
      }
    case .cleaningOne:
      coordinator.start()
      try await wait(coordinator, "one voice is found and some sections are clean") {
        $0.speakerStepState == .finished && $0.parts.count > 3
      }
    case .done:
      coordinator.start()
      try await wait(coordinator, "the file is done, saved and labeled") {
        $0.state == .finished && $0.step == .done && $0.isSavedToHistory
          && $0.speakerStepState == .finished
      }
    case .noSpeech:
      coordinator.start()
      try await wait(coordinator, "the file is refused") { $0.state == .rejected(.noSpeechFound) }
    }
    return coordinator
  }

  private static func wait(
    _ coordinator: FileImportCoordinator, _ what: Comment,
    until condition: @MainActor (FileImportCoordinator) -> Bool
  ) async throws {
    let reached = await settleUntilObserved { condition(coordinator) }
    try #require(reached, what)
  }

  private struct Words {
    var text = ""
    var timings: [ASRWordTiming] = []
    var segments: [SpeakerSegment] = []
  }

  /// A made-up meeting: turns by five speakers spread over the whole file, each word timed.
  private static func words() -> Words {
    let lines = [
      "Good evening, everyone. Um, thank you for coming to the meeting about the new park.",
      "Thank you. Um, the first question is about the trees along the north side.",
      "We plan to keep every tree that is healthy, and um, plant forty more in spring.",
      "How long will the work take, and um, when can people use the path again?",
      "The path opens in June. The playground um, needs four more weeks after that.",
    ]
    let turnCount = 60
    let turnMs = Int(seconds * 1_000) / turnCount
    var words = Words()
    for turn in 0..<turnCount {
      let speaker = [0, 1, 0, 2, 0, 3, 1, 4][turn % 8]
      let line = lines[speaker].split(separator: " ")
      let start = turn * turnMs
      for (index, word) in line.enumerated() {
        if !words.text.isEmpty { words.text += " " }
        let from = words.text.utf16.count
        words.text += word
        let wordStart = start + 500 + index * 400
        words.timings.append(
          ASRWordTiming(
            word: String(word), range: from..<words.text.utf16.count, startMs: wordStart,
            endMs: wordStart + 350))
      }
      words.segments.append(
        SpeakerSegment(
          speakerId: speakers[speaker], startMs: start, endMs: start + turnMs - 200, quality: 1))
    }
    return words
  }

  /// A plain drawn picture in place of a video frame.
  nonisolated private static func still() -> CGImage? {
    guard
      let context = CGContext(
        data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
      let gradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [
          CGColor(red: 0.16, green: 0.24, blue: 0.44, alpha: 1),
          CGColor(red: 0.62, green: 0.44, blue: 0.36, alpha: 1),
        ] as CFArray, locations: [0, 1])
    else { return nil }
    context.drawLinearGradient(
      gradient, start: .zero, end: CGPoint(x: 640, y: 360), options: [])
    return context.makeImage()
  }
}
