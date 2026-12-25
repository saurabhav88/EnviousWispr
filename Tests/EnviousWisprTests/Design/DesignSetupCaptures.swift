import AVFoundation
import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import SwiftUI

@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprServices
@testable import EnviousWisprStorage

/// First-run Setup for the screen atlas (#4506): the steps no hand photo shows, drawn offscreen
/// through the real `SetupWindowRoot`, light and dark. `DesignAtlasRender` calls it for every
/// atlas picture whose source is `{"setup": "<screen>"}`.
///
/// The Mac is made up and fixed, so every run shows the same choices: English, 32 GB of memory,
/// Apple Intelligence available, Parakeet Ultra picked for speech and EG-1 for polish. The flow
/// runs on `OnboardingCoordinatorTests.World`, whose owners are doubles: nothing downloads,
/// records, loads a model, asks for a permission or reads a real setting. Model sizes and measured
/// facts come from the app's own bundled files.
/// One thing follows the Mac that draws: the Accessibility card's words depend on its macOS version
/// (`SetupPermissions.usesAddMenu`).
///
/// What the pictures do not show:
/// - The window frame: they hold the content below the title bar (`hand-setup-welcome` shows the
///   frame and the title bar).
/// - Motion: everything rests as it does under Reduce Motion, so the film shows the last picture
///   of a scene.
/// - The keyboard focus ring: an offscreen window never has keyboard focus.
@MainActor
enum DesignSetupCaptures {

  /// Every screen `capture` draws, in the order a person meets them.
  static let screens = [
    "speechCompare", "polishIntro", "polishSeeAll", "polishSeeAllCloud", "downloads",
    "permissions", "permissionsAccessibility", "key", "gettingReady", "practice", "film",
    "filmEnd",
  ]

  static let size = CGSize(width: SetupLayout.windowWidth, height: SetupLayout.contentHeight)

  static func capture(_ screen: String, dark: Bool, name: String, into directory: URL) throws
    -> DesignRenderHarness.Capture
  {
    let stage = try Stage(screen)
    defer { stage.close() }
    let root = SetupWindowRoot(model: stage.model)
      .environment(\.overlayReduceMotionOverride, true)
      .environment(\.holdsAnimatedMarksStill, true)
      .environment(\.enviousButtonShape, .roundedRect)
      .environment(\.locale, Locale(identifier: "en_US"))
      .transaction { $0.disablesAnimations = true }
    let host = NSHostingView(rootView: root)
    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = host.appearance
    window.contentView = host
    defer {
      window.contentView = nil
      window.close()
    }
    DesignPageCaptures.settle(host, window)
    guard host.bounds.size == size else {
      throw DesignRenderHarness.RenderError("\(name): the host is \(host.bounds.size), not \(size)")
    }
    return try DesignRenderHarness.writePNG(of: host, size: size, name: name, into: directory)
  }

  // MARK: - The flow, walked to one screen

  /// One Setup flow over doubles, moved to `screen` with the events its buttons send.
  @MainActor private final class Stage {
    let world = OnboardingCoordinatorTests.World()
    let coordinator: OnboardingCoordinator
    let model: SetupScreenModel
    private var suite: String?

    init(_ screen: String) throws {
      let held = SetupPolishTests.held(memory: 32, afm: .available)
      world.recommended = held
      world.advice = { SetupPolishTests.held(memory: 32, afm: .available, language: $0 ?? .auto) }
      world.permissions = (microphone: false, accessibility: false)
      coordinator = world.coordinator()
      model = SetupScreenModel(coordinator: coordinator)
      model.sources = try DesignSetupCaptures.sources()
      coordinator.begin()
      try walk(to: screen)
    }

    func close() {
      model.detach()
      if let suite { TestDefaults.suite(suite)?.removePersistentDomain(forName: suite) }
    }

    private func send(_ events: OnboardingEvent...) { events.forEach { coordinator.send($0) } }

    private func expect(_ step: OnboardingStep, _ screen: String) throws {
      guard coordinator.state.step == step, model.state.step == step else {
        throw DesignRenderHarness.RenderError(
          "\(screen): Setup is on \(coordinator.state.step), not \(step)")
      }
    }

    private func walk(to screen: String) throws {
      let ready = OnboardingReadiness(
        speech: .parakeet, polish: "eg1.full", speechInstalled: true, engineWarm: true,
        polishReady: true, microphoneGranted: true, accessibilityGranted: true)
      let granted = OnboardingReadiness(microphoneGranted: true, accessibilityGranted: true)

      send(.next, .chooseLanguage(.locked("en")), .next)  // Speech pick
      if screen == "speechCompare" {
        send(.compareSpeech)
        return try expect(.speechCompare, screen)
      }
      send(.chooseSpeech(.parakeet))
      if screen == "polishIntro" { return try expect(.polishIntro, screen) }
      send(.next)  // AI polish pick
      if screen == "polishSeeAll" || screen == "polishSeeAllCloud" {
        send(.seeAllPolish)
        if screen == "polishSeeAllCloud" {
          model.showSeeAllTab(.cloud)
          guard model.seeAllTab == .cloud else {
            throw DesignRenderHarness.RenderError("\(screen): the Cloud tab did not open")
          }
        }
        return try expect(.polishSeeAll, screen)
      }
      send(.choosePolish("eg1.full"))
      if screen == "downloads" {
        model.sources.downloads = {
          SetupGateTests.p(speech: .downloading(fraction: 0.5), polish: "eg1.full")
        }
        return try expect(.downloads, screen)
      }
      send(.next)
      if screen == "permissions" || screen == "permissionsAccessibility" {
        let microphone: AVAuthorizationStatus = screen == "permissions" ? .notDetermined : .authorized
        model.sources.permissions = SetupPermissionsSources(
          microphone: { microphone }, accessibilityAllowed: { false },
          dictationKey: { "Right Option" },
          actions: SetupPermissionsActions(microphone: {}, accessibility: { _ in }))
        return try expect(.permissions, screen)
      }
      send(.readinessChanged(granted))
      if screen == "key" { return try expect(.key, screen) }
      if screen == "gettingReady" {
        send(.next)
        model.sources.downloads = {
          SetupGateTests.p(
            speech: .installed, polish: "eg1.full", polishPhase: .downloading(fraction: 0.34),
            prep: .downloading, warm: true)
        }
        let offer = SetupSkipAheadOffer(form: .card, visit: 1, pick: "eg1.full", secondsLeft: 360)
        model.sources.skipAhead = SetupSkipAheadSources(
          offer: { offer }, skip: { _, _ in }, keepWaiting: { _, _ in })
        return try expect(.gettingReady, screen)
      }
      send(.readinessChanged(ready), .next)
      if screen == "practice" {
        try addPractice()
        guard model.isPracticeUsable else {
          throw DesignRenderHarness.RenderError("\(screen): Practice is not ready for a take")
        }
        return try expect(.practice, screen)
      }
      send(.practiceSucceeded)
      let film = ["film": FilmScene.land, "filmEnd": FilmScene.yours]
      guard let scene = film[screen],
        let index = FilmScript.scenes.firstIndex(where: { $0.scene == scene })
      else { throw DesignRenderHarness.RenderError("unknown Setup screen \(screen)") }
      // A playing clock whose start lies in the future stands on one film second: the picture has
      // the Pause button of a playing film and does not change from run to run.
      var clock = OnboardingClock(length: FilmScript.length, startingAt: .distantFuture)
      clock.seek(
        to: FilmScript.start(of: index) + FilmScript.scenes[index].duration - 0.2,
        at: .distantFuture)
      let playback = SetupFilmPlayback()
      playback.clock = clock
      model.sources.filmPlayback = playback
      model.setWindowVisible(true)
      try expect(.film, screen)
    }

    /// Practice waiting for its first take: idle dictation doubles and no microphone list, so the
    /// microphone menu shows Auto.
    private func addPractice() throws {
      let name = "ew.designSetup.\(UUID().uuidString)"
      guard let defaults = TestDefaults.suite(name) else {
        throw DesignRenderHarness.RenderError("no isolated defaults for \(name)")
      }
      suite = name
      let audio = RouterTestAudioCapture()
      let asr = RouterTestASRManager()
      let store = TranscriptStore(
        directory: TestTemporaryDirectory.url.appending(path: "ew-design-setup-\(UUID())"))
      let live = LiveRecordingState(
        drivers: DictationDriverRoster(
          parakeet: DictationRuntimeFixtures.makeParakeetDriver(
            audioCapture: audio, asrManager: asr, store: store),
          whisper: DictationRuntimeFixtures.makeWhisperPipeline(audioCapture: audio, store: store)),
        audioCapture: audio, asrManager: asr)
      let devices = AudioDeviceList(
        choices: MicrophoneChoiceOwner(lane: CoreAudioQueryLane(label: "design.setup")),
        startReading: false)
      model.sources.practice = SetupPracticeSources(
        settings: SettingsManager(defaults: defaults), devices: devices, live: live,
        report: { _, _ in })
      model.sources.practiceProgress = SetupPracticeProgress()
    }
  }

  // MARK: - Facts from the app's own files

  /// The owner facts the screens show, from the bundled model files; no factory reaches a real one.
  private static func sources() throws -> SetupScreenSources {
    var sources = SetupScreenSources()
    sources.egOneSizeCatalog = EGOneSizeCatalog(
      facts: try JSONDecoder().decode(EGOneSizeFacts.self, from: resource("eg1-size-facts")),
      downloadBytes: [
        .full: try totalBytes("eg1-mlx-delivery-manifest"),
        .mini: try totalBytes("eg1-mini-delivery-manifest"),
        .micro: try totalBytes("eg1-micro-delivery-manifest"),
      ])
    sources.s1MiniDownloadBytes = try totalBytes("s1-delivery-manifest")
    sources.physicalMemoryBytes = 32 << 30
    sources.adviceSuggestsSmall = { false }
    sources.makeCloudPanel = { _ in SetupWindowRootTests.inertCloudPanel() }
    sources.closeSetup = {}
    return sources
  }

  private static func resource(_ name: String) throws -> Data {
    try Data(
      contentsOf: RepoRoot.url.appending(path: "Sources/EnviousWispr/Resources/\(name).json"))
  }

  private static func totalBytes(_ manifest: String) throws -> Int64 {
    struct Manifest: Decodable { let totalBytes: Int64 }
    return try JSONDecoder().decode(Manifest.self, from: resource(manifest)).totalBytes
  }
}
