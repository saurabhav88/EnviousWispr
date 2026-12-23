import AppKit
import EnviousWisprASR
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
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
    case first, setup, setupAudio, speech, polish, transcribing, cleaning, done, noSpeech
  }

  /// The page area of a 1440x840 window, of the window as it first opens (1100x760), of an
  /// 820x620 one and of the smallest (750x400).
  static let sizes: [(name: String, size: CGSize)] = [
    ("wide", CGSize(width: 1198, height: 773)), ("open", CGSize(width: 858, height: 693)),
    ("default", CGSize(width: 578, height: 553)),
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

  private static func photograph(
    _ coordinator: FileImportCoordinator, size: CGSize, dark: Bool, name: String, into folder: URL
  ) async throws {
    let (home, _, meetings) = try SettingsMapRenderingTests.meetingsEnvironment()
    home.settings.llmProvider = .egOne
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
    let page = meetings(
      AnyView(
        TranscribeFileView().environment(coordinator)
          .environment(ImportedSources(coordinator: history, arbiter: PlaybackArbiter()))))
    _ = try await SettingsMapRenderingTests.$captureHook.withValue(hook) {
      try await SettingsMapRenderingTests.registrations(page)
    }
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
        .labeled(count: speakers.count, segments: words.segments)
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
          if scene == .cleaning, index == pieces.count / 3 {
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
    case .polish: coordinator.openSetupPage(.polish)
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
