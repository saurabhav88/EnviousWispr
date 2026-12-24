import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprAudio
import EnviousWisprContacts
import EnviousWisprCore
import EnviousWisprLlamaEngine
import EnviousWisprModelDelivery
import EnviousWisprPipeline
import SwiftUI
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprLLM
@testable import EnviousWisprLivePreview
@testable import EnviousWisprLocalPolish
@testable import EnviousWisprPostProcessing
@testable import EnviousWisprServices
@testable import EnviousWisprStorage

/// #3482 PR A, plan §3a(c) and §3.6 item 4: render the real Settings pages in every state that
/// exposes a conditional control, and collect what each page registers with the Settings Map.
/// What each state must register is frozen in an independent fixture
/// (`Tests/Fixtures/settings-map/render-states.json`), reviewed against the pages and never read
/// from SettingsMap; the map's own claims (always shown, parents, fallbacks) are checked against
/// the same renders as a second, consistency layer.
@MainActor
@Suite("Settings Map rendering (#3482)", .serialized, .tags(.productOutcome))
struct SettingsMapRenderingTests {
  init() { _ = NSApplication.shared }

  @MainActor final class Box { var value: [SettingsMapRegistration] = [] }

  /// Where a render also leaves the focus adapters its pages published (#3482 chunk 5b). A task
  /// local, so a test that wants them sets it for its own render and no other suite sees it.
  @MainActor final class FocusSink { var kinds: [SettingsMapID: SettingsArrivalFocusKind] = [:] }
  @TaskLocal static var focusSink: FocusSink?

  /// How many AppKit views of a rendered page can become key views (tab stops), counted after the
  /// final layout; written for a render only when a test sets the sink.
  @MainActor final class TabStopSink { var keyViews = -1 }
  @TaskLocal static var tabStopSink: TabStopSink?

  /// The places the page's arrival owner can see (`SettingsRevealAnchorKey`), written for a
  /// render only when a test sets the sink (#3545).
  @MainActor final class RevealSink {
    var ids: Set<SettingsMapID> = []
    /// Each place with the content it was drawn in (#3545).
    var places: [SettingsMapID: SettingsArrivalContent?] = [:]
  }
  @TaskLocal static var revealSink: RevealSink?
  /// The page tag the window's `page { }` sets around a page, for a render that hosts a page
  /// without that wrapper (#3545).
  @TaskLocal static var pageTag: SettingsArrivalContent?

  /// #4506: lets `DesignRenderHarness` photograph a page this suite builds, at the harness's own
  /// size and appearance, once the page is ready (after any `until` wait). Nil for every test in
  /// this suite, which then renders exactly as before.
  struct CaptureHook: @unchecked Sendable {
    let size: CGSize
    let appearance: NSAppearance
    let wrap: @MainActor (AnyView) -> AnyView
    let capture: @MainActor (NSView, NSWindow) throws -> Void
  }
  @TaskLocal static var captureHook: CaptureHook?

  /// Tab stops the page itself declares. A focused text field hosts AppKit's shared field editor
  /// (an `NSTextView` with `isFieldEditor`), which also answers `canBecomeKeyView`; it is editing
  /// machinery that comes and goes with focus, not a stop the page adds, so it is not counted
  /// (#4224: whether a field held focus at the counting instant changed the count).
  static func keyViewCount(_ view: NSView) -> Int {
    if let editor = view as? NSTextView, editor.isFieldEditor { return 0 }
    return (view.canBecomeKeyView && !view.isHidden ? 1 : 0)
      + view.subviews.reduce(0) { $0 + keyViewCount($1) }
  }

  /// Everything a rendered view registers, in render order. When `ready` is given, the read
  /// waits for the page's own preference updates (an appear-time key read, a status probe)
  /// until it holds; the deadline is a hang guard, never a pass condition.
  static func registrations(
    _ view: AnyView, width: CGFloat = 900, height: CGFloat = 2600,
    afterFirstLayout: (@MainActor () -> Void)? = nil,
    until ready: ((Set<SettingsMapID>) -> Bool)? = nil
  ) async throws -> [SettingsMapRegistration] {
    let box = Box()
    let sink = focusSink
    let tabStopSink = tabStopSink
    let revealSink = revealSink
    let hook = captureHook
    let width = hook?.size.width ?? width
    let height = hook?.size.height ?? height
    let (changes, continuation) = AsyncStream<Void>.makeStream()
    let root =
      (hook?.wrap(view) ?? view)
      .environment(\.settingsArrivalContent, pageTag)
      .frame(width: width, height: height)
      .onPreferenceChange(SettingsMapRegistrationKey.self) { value in
        MainActor.assumeIsolated { box.value = value }
        continuation.yield()
      }
      .onPreferenceChange(SettingsArrivalFocusKey.self) { value in
        MainActor.assumeIsolated { sink?.kinds = value }
      }
      .onPreferenceChange(SettingsRevealAnchorKey.self) { value in
        MainActor.assumeIsolated {
          revealSink?.ids = Set(value.keys)
          revealSink?.places = value.mapValues(\.content)
        }
      }
    let host = NSHostingView(rootView: root)
    host.frame = CGRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    if let hook {
      host.appearance = hook.appearance
      window.appearance = hook.appearance
    }
    window.contentView = host
    defer { window.contentView = nil }
    host.layoutSubtreeIfNeeded()
    host.layoutSubtreeIfNeeded()
    // A person's action after the page appeared (typing a key, for example).
    afterFirstLayout?()
    host.layoutSubtreeIfNeeded()
    if let ready {
      while !ready(Set(mapped(box.value))) {
        // deadline-fallback: same 5 s hang guard as the advisory harness.
        let signalled = try await withThrowingTimeout(seconds: 5) {
          var iterator = changes.makeAsyncIterator()
          return await iterator.next() != nil
        }
        try #require(signalled, "the page stopped updating before it was ready")
        host.layoutSubtreeIfNeeded()
      }
    }
    continuation.finish()
    tabStopSink?.keyViews = keyViewCount(host)
    try hook?.capture(host, window)
    return box.value
  }

  static func mapped(_ list: [SettingsMapRegistration]) -> [SettingsMapID] {
    list.compactMap { if case .mapped(let id) = $0 { id } else { nil } }
  }

  static func exempt(_ list: [SettingsMapRegistration]) -> [SettingsMapExemption: Int] {
    var counts: [SettingsMapExemption: Int] = [:]
    for case .exempt(let reason) in list { counts[reason, default: 0] += 1 }
    return counts
  }

  /// Checks every rendered state shares: no test-only fixture rows, no identity registered twice,
  /// and nothing from another destination.
  static func checkCommon(
    _ list: [SettingsMapRegistration], on destination: SettingsDestination, label: String,
    allowEmpty: Bool = false
  ) {
    #expect(
      allowEmpty || !list.isEmpty, "\(label): the page registered nothing, which is not a pass")
    #expect(
      !list.contains(.exempt(.renderFixture)), "\(label): a test fixture row on a real page")
    let ids = mapped(list)
    let repeated = Dictionary(ids.map { ($0, 1) }, uniquingKeysWith: +).filter { $0.value > 1 }
    #expect(
      repeated.isEmpty, "\(label): registered twice: \(repeated.keys.map(\.rawValue).sorted())")
    // A page's tab strip registers every tab of that page.
    let strip: Set<SettingsMapID> =
      switch destination {
      case .dictation: Set(DictationTab.allCases.map(\.mapID))
      case .appSettings: Set(AppSettingsTab.allCases.map(\.mapID))
      case .dictionary: Set(DictionaryTab.allCases.map(\.mapID))
      case .meetings: Set(MeetingsTab.allCases.map(\.mapID))
      default: []
      }
    // Each row sits under the heading the map names as its parent: the nearest heading drawn
    // before it on the page. Read from the render, so a misplaced parent shows.
    var heading: SettingsMapID?
    for id in ids {
      let node = SettingsMap.node(id)
      if Self.headings.contains(id) {
        heading = id
        continue
      }
      guard let parent = node.parent, Self.headings.contains(parent) else { continue }
      #expect(
        heading == parent,
        "\(label): \(id.rawValue) is drawn under \(heading?.rawValue ?? "no heading"), the map says \(parent.rawValue)"
      )
    }
    for id in ids where !strip.contains(id) {
      let node = SettingsMap.node(id)
      #expect(
        node.destination == destination || node.destination == nil,
        "\(label): \(id.rawValue) belongs to \(String(describing: node.destination))")
    }
  }

  /// Headings that hold rows: the map's sections, and the headings drawn as items.
  static let headings: Set<SettingsMapID> = SettingsMap.headingIDs

  /// Where an arrival lands (the target, or the node itself for a heading or tab) for every node
  /// the map says is always on screen when `destination` is shown. A choice inside a menu lands
  /// on its menu, so the menu is what must render.
  static func alwaysShown(
    on destination: SettingsDestination, dictionaryTab: DictionaryTab? = nil,
    includeTabs: Bool = true
  ) -> Set<SettingsMapID> {
    Set(
      SettingsMap.nodes.filter { node in
        node.destination == destination && node.visibility == .always
          && node.structure != .page && node.structure != .window
          && (includeTabs || node.structure != .tab)
          && (dictionaryTab == nil || node.dictionaryTab == dictionaryTab)
      }.map { $0.target ?? $0.id })
  }

  /// Fails with the names of map entries a render did not show.
  static func expectShown(
    _ wanted: Set<SettingsMapID>, in list: [SettingsMapRegistration], label: String
  ) {
    let missing = wanted.subtracting(mapped(list)).map(\.rawValue).sorted()
    #expect(missing.isEmpty, "\(label): the map says these show, the page did not: \(missing)")
  }

  // MARK: - The states

  /// One rendered state: what the page registered and the page it was.
  struct Rendered {
    let list: [SettingsMapRegistration]
    let destination: SettingsDestination
    /// Map nodes this state must show because the map calls them always shown on this page.
    let alwaysOnThisPage: Set<SettingsMapID>
  }

  /// Every state the matrix renders. Labels are the fixture's keys.
  nonisolated static let stateLabels: [String] =
    DictationTab.allCases.map { "dictation.\($0.rawValue)" } + [
      "dictation.engine.choicesOpen", "dictation.engine.allLanguagesAuto",
      "dictation.engine.allLanguagesReady", "dictation.engine.allLanguagesDownloading",
      "dictation.engine.allLanguagesPaused", "dictation.engine.allLanguagesFailed",
      "dictation.engine.switchesOn", "dictation.engine.fastDownloading",
      "dictation.engine.allLanguagesReadyOpen",
      "dictation.microphone.multiInput", "dictation.microphone.fastUnsupported",
      "dictation.pill.off",
      "dictation.livePreview.universal", "dictation.livePreview.off",
      "dictation.livePreview.noPacks", "dictation.livePreview.languageMissing",
      "dictation.livePreview.appleUnsupported",
      "aiPolish.off", "aiPolish.appleIntelligence", "aiPolish.egOne", "aiPolish.s1Mini",
      "aiPolish.openAI", "aiPolish.gemini", "aiPolish.claude", "aiPolish.openAI.savedKey",
      "aiPolish.openAI.draftKey", "aiPolish.openAI.planSignIn", "aiPolish.openAI.planSignedIn",
      "aiPolish.egOne.downloading", "aiPolish.egOne.paused", "aiPolish.egOne.failed",
      "aiPolish.egOne.installed",
      "aiPolish.ollama.notInstalled", "aiPolish.ollama.notRunning", "aiPolish.ollama.noModels",
      "aiPolish.ollama.ready", "aiPolish.ollama.error", "aiPolish.ollama.pulling",
      "dictionary.yourWords.empty", "dictionary.yourWords.withWords",
      // #5268: the switching card after its Dismiss button was pressed.
      "dictionary.yourWords.cardHidden",
      "dictionary.yourWords.searching", "dictionary.vocabularyPacks", "dictionary.selfLearning",
      "dictionary.selfLearning.memory", "dictionary.contacts", "dictionary.help",
      "snippets", "snippets.empty", "snippets.searching", "snippets.cardHidden", "keybinds",
      "keybinds.stickyKeysTap",
    ] + AppSettingsTab.allCases.map { "appSettings.\($0.rawValue)" } + [
      "appSettings.permissions.denied", "appSettings.privacy.restartNeeded",
      "appSettings.appearance.languageChange", "transcribeFile",
    ] + MeetingsTab.allCases.map { "meetings.\($0.rawValue)" } + [
      // #4287: the Summaries tab with an engine chosen (collapsed card, setup card shown).
      "meetings.summaries.openAI",
      // #4443: EG-M is selectable across all Macs; its setup shows Download vs Ready + Remove.
      "meetings.summaries.egM", "meetings.summaries.egM.installed",
      // #4320: the Models tab with a live engine chosen, which shows the Live Preview language row.
      "meetings.models.universal",
    ]

  static func render(_ label: String) async throws -> Rendered {
    let parts = label.split(separator: ".").map(String.init)
    switch parts[0] {
    case "dictation": return try await dictation(label)
    case "aiPolish": return try await aiPolish(label)
    case "dictionary": return try await dictionary(label)
    case "snippets": return try await snippets(label)
    case "keybinds":
      let list = try await keybindsRender(label)
      return Rendered(
        list: list, destination: .keybinds, alwaysOnThisPage: alwaysShown(on: .keybinds))
    case "appSettings": return try await appSettings(label)
    case "transcribeFile": return try await transcribeFile()
    case "meetings": return try await meetings(label)
    default: throw StateError.unknown(label)
    }
  }

  enum StateError: Error { case unknown(String) }

  static func dictationPage(
    _ tab: DictationTab, scenario: DictationSettingsRenderHarness.Scenario = .init()
  ) async throws -> AnyView {
    try await DictationSettingsRenderHarness.page(tab: tab, german: false, scenario: scenario)
  }

  static let multiInputDevice = AudioInputDevice(
    id: 7_701, name: "Scarlett 2i2", uid: "fixture-usb-2in", inputChannelCount: 2)

  static func dictation(_ label: String) async throws -> Rendered {
    let parts = label.split(separator: ".").map(String.init)
    let tab = try #require(DictationTab(rawValue: parts[1]))
    var scenario = DictationSettingsRenderHarness.Scenario()
    var ordinary = false
    switch parts.count > 2 ? parts[2] : "" {
    case "": ordinary = true
    case "choicesOpen": scenario.expanded = true
    case "allLanguagesAuto":
      scenario.backend = .whisper
      scenario.mode = .auto
    case "allLanguagesReady":
      scenario.backend = .whisper
      scenario.setupState = .ready
    case "allLanguagesReadyOpen":
      // #5414: the open list with a model on this Mac, so its footer offers "Remove a model".
      scenario.backend = .whisper
      scenario.setupState = .ready
      scenario.expanded = true
    case "allLanguagesDownloading":
      scenario.backend = .whisper
      scenario.setupState = .downloading(progress: 0.4, status: "")
    case "allLanguagesPaused":
      scenario.backend = .whisper
      scenario.setupState = .paused
    case "allLanguagesFailed":
      scenario.backend = .whisper
      scenario.setupState = .error("fixture")
    case "switchesOn":
      scenario.stopOnSilence = true
      scenario.spokenPunctuation = true
    case "fastDownloading":
      scenario.fastDelivery = .downloading(fractionCompleted: 0.3, bytesWritten: 3, totalBytes: 10)
    case "multiInput":
      scenario.devices = [multiInputDevice]
      scenario.preferredInputUID = multiInputDevice.uid
    case "fastUnsupported": scenario.fastBluetoothSupported = false
    case "off": scenario.previewOn = false
    case "universal": scenario.previewEngine = .universal
    case "appleUnsupported": scenario.appleSupported = false
    case "noPacks": scenario.installed = []
    case "languageMissing": scenario.active = .needsDownload(name: "German")
    default: throw StateError.unknown(label)
    }
    scenario.label = label
    let list = try await registrations(try await dictationPage(tab, scenario: scenario))
    if ordinary {
      let ids = Set(mapped(list))
      #expect(ids.contains(tab.mapID), "the \(tab.rawValue) tab itself is not registered")
      for required in dictationAlways[tab] ?? [] {
        #expect(ids.contains(required), "\(label): \(required.rawValue) is missing")
      }
    }
    return Rendered(
      list: list, destination: .dictation(tab),
      alwaysOnThisPage: alwaysShown(on: .dictation(tab)))
  }

  /// Controls each Dictation tab shows in its ordinary state (written from the pages, not
  /// read from the map).
  static let dictationAlways: [DictationTab: [SettingsMapID]] = [
    .engine: [
      .sectionTranscriptionEngine, .transcriptionEngine, .transcriptionEngineChange,
      .currentEngineSection, .fasterTranscription, .sectionEngineShared, .stopOnSilence,
      .fillerRemoval, .spokenEmoji, .spokenPunctuation, .unloadModelAfter, .lockedLanguage,
    ],
    .microphone: [
      .sectionMicrophone, .inputDevice, .micReadiness, .mediaDuringDictation, .silentMicWarning,
      .sectionBluetooth, .fastBluetoothMode, .showBluetoothTips, .bluetoothGuide, .bluetoothGuideLearnMore,
    ],
    .livePreview: [
      .sectionLivePreview, .livePreview, .sectionPreviewEngine, .previewEngine,
      .previewEngineCompare, .previewEngineApple, .previewEngineUniversal,
    ],
    .pill: [.sectionPill, .pillPosition, .pillStyle],
    .chimes: [.sectionChimes, .recordingChimes, .recordingChime],
    .clipboard: [
      .sectionClipboard, .automaticDictationPaste, .autoCopyToClipboard, .restoreClipboard,
      .keepOutOfClipboardHistory, .remoteDesktopPaste,
      .smartInsertion,
      .sectionQuickAddClipboard, .quickAddClipboardFallback,
    ],
  ]

  // MARK: - Isolated environment for the other pages

  static let scratch = TestTemporaryDirectory.url
    .appending(path: "ew-settings-map-render-\(UUID().uuidString)")

  /// One isolated home: preferences, key files, words, snippets and runtimes. Nothing reaches
  /// the real Keychain, Application Support, a model server or the network (Ollama renders take
  /// a service whose daemon, catalog, binary lookup and pull are all replaced).
  struct Home {
    let defaults: UserDefaults
    let settings: SettingsManager
    let keys: KeychainManager
    let setup: SetupCoordinator
    let egOne: LocalPolishRuntime
    let s1: LocalPolishRuntime
    /// #5394: signed out; nothing here reaches a browser, OpenAI or a saved session.
    let chatGPT: ChatGPTSignInCoordinator
    let directory: URL

    @MainActor init(
      provider: LLMProvider = .none, ollama: OllamaSetupService? = nil,
      seed: (UserDefaults) -> Void = { _ in }
    ) throws {
      directory = SettingsMapRenderingTests.scratch.appending(path: UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      defaults = try #require(TestDefaults.suite("ew.settingsMapRender.\(UUID().uuidString)"))
      // Seeded before the manager exists, so no change handler (or its telemetry) runs.
      defaults.set(provider.rawValue, forKey: "llmProvider")
      // A fixed name, so the Summaries name field never shows this Mac's account name as its
      // placeholder in a rendered or committed picture.
      defaults.set("Alex Rivera", forKey: "meetingSummaryUserName")
      seed(defaults)
      settings = SettingsManager(defaults: defaults)
      chatGPT = chatGPTForRendering(settings)
      keys = KeychainManager(
        backend: .legacyFiles,
        legacyStore: FileLegacyKeyStore(storageDirectory: directory.appending(path: "keys")))
      setup = SetupCoordinator(
        asrManager: RouterTestASRManager(),
        whisperSetup: WhisperSetupService(
          engineMutationScope: .alwaysAllowedForTesting, readAvailability: { .notDownloaded }),
        setupStateReader: { .notDownloaded }, preloadAction: {}, ollamaStatusProbe: { _ in },
        ollamaSetup: ollama)
      egOne = LocalPolishRuntime(
        manifest: nil, serverBinaryURL: nil, delivery: nil,
        engine: TestLocalPolishEngine(), defaults: defaults)
      s1 = LocalPolishRuntime(
        manifest: nil, serverBinaryURL: nil, delivery: nil,
        engine: LlamaServerEngine(),
        defaults: defaults, modelID: .s1Mini)
    }

    /// Everything the AI Polish and Transcribe a File pages read.
    @MainActor func polish(_ view: some View) -> AnyView {
      AnyView(
        view.environment(settings).environment(setup)
          .environment(AIAvailabilityCoordinator())
          .environment(
            LLMModelDiscoveryCoordinator(
              keychainManager: keys, cacheDefaults: defaults, savedKeyPresence: SavedKeyPresence(),
              discoverModels: { _, _ in [] })
          )
          .environment(SavedKeyPresence())
          .environment(chatGPT).environment(chatGPT.account)
          .environment(egOne).environment(LocalPolishRuntimeSet(egOne: egOne, s1Mini: s1))
          .environment(\.keychainManager, keys))
    }
  }

  // MARK: - AI Polish

  /// The local Ollama daemon as a render sees it: unreachable (nil status), or answering `/`
  /// with `status` and `/api/tags` with `models`. Nothing leaves the process.
  static func daemon(status: Int?, models: [String])
    -> @Sendable (URLRequest) async throws -> (Data, URLResponse)
  {
    { request in
      guard let status, let url = request.url else { throw URLError(.cannotConnectToHost) }
      let body =
        url.path == "/api/tags"
        ? try JSONSerialization.data(withJSONObject: ["models": models.map { ["name": $0] }])
        : Data()
      let response = try #require(
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
      return (body, response)
    }
  }

  /// Ollama in one setup state, with every boundary the page reaches on appear replaced: the
  /// binary lookup, the local daemon, the ollama.com catalog and the model pull.
  static func ollamaRender(_ state: String) async throws -> [SettingsMapRegistration] {
    let installed: Bool
    let daemon: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    let expected: SettingsMapID
    switch state {
    case "notInstalled":
      (installed, daemon, expected) = (
        false, Self.daemon(status: nil, models: []), .ollamaDownloadOllama
      )
    case "notRunning":
      (installed, daemon, expected) = (true, Self.daemon(status: nil, models: []), .ollamaStart)
    case "noModels":
      (installed, daemon, expected) = (
        true, Self.daemon(status: 200, models: []), .ollamaDownloadModel
      )
    case "ready":
      (installed, daemon, expected) = (
        true, Self.daemon(status: 200, models: ["fixture:1b"]), .ollamaServer
      )
    case "error":
      (installed, daemon, expected) = (true, Self.daemon(status: 503, models: []), .ollamaTryAgain)
    case "pulling":
      (installed, daemon, expected) = (
        true, Self.daemon(status: 200, models: []), .ollamaCancelPull
      )
    default: throw StateError.unknown(state)
    }
    let service = OllamaSetupService(
      cloudCatalogClient: OllamaCloudCatalogClient { _, _ in throw URLError(.notConnectedToInternet)
      },
      findOllamaBinaryOverride: { installed ? "/fixture/ollama" : nil },
      localDaemonTransport: daemon,
      // Parks until cancelled, so the real pull state holds and nothing is downloaded.
      pullPerformer: { _ in
        try await Task.sleep(for: .seconds(3_600))
        throw CancellationError()
      })
    // Detection records its last verdict in the standard defaults; restore it afterwards.
    let key = "OllamaSetupService.lastKnownReady"
    let saved = UserDefaults.standard.object(forKey: key)
    defer {
      if let saved {
        UserDefaults.standard.set(saved, forKey: key)
      } else {
        UserDefaults.standard.removeObject(forKey: key)
      }
      service.cancelPull()
    }
    // An empty model keeps the ready state from warming a model over the network.
    let home = try Home(provider: .ollama, ollama: service) { defaults in
      defaults.set("", forKey: "llmModel")
      defaults.set("", forKey: "ollamaModel")
    }
    if state == "pulling" { service.pullModel("fixture:1b") }
    return try await registrations(
      home.polish(AIPolishSettingsView()), until: { $0.contains(expected) })
  }

  static func aiPolish(_ label: String) async throws -> Rendered {
    let parts = label.split(separator: ".").map(String.init)
    if parts[1] == "ollama" {
      let list = try await ollamaRender(parts[2])
      return Rendered(
        list: list, destination: .aiPolish, alwaysOnThisPage: alwaysShown(on: .aiPolish))
    }
    let provider: LLMProvider =
      parts[1] == "off" ? .none : try #require(LLMProvider(rawValue: parts[1]))
    let state = parts.count > 2 ? parts[2] : ""
    let home = try Home(provider: provider) {
      if state.hasPrefix("plan") { $0.set("chatgpt_plan", forKey: "openAIAuthMode") }
    }
    var ready: ((Set<SettingsMapID>) -> Bool)?
    let model = ProviderSetupModel()
    var afterFirstLayout: (@MainActor () -> Void)?
    switch state {
    case "", "planSignIn": break
    case "planSignedIn":
      home.chatGPT.account.apply(.signedIn(email: "a@example.com", planUse: true, block: nil))
    case "draftKey":
      // Typed after the page loaded its (empty) saved key, and never saved.
      afterFirstLayout = { model.openAIKey = "sk-fixture-draft" }
      ready = { $0.contains(.apiKeyReveal) }
    case "savedKey":
      try home.keys.store(key: KeychainManager.openAIKeyID, value: "fixture-not-a-key")
      ready = { $0.contains(.apiKeyClear) }
    case "downloading":
      home.egOne.applyInstallStateForTesting(.downloading(fractionCompleted: 0.3, upgrade: nil))
    case "paused": home.egOne.applyInstallStateForTesting(.paused)
    case "failed": home.egOne.applyInstallStateForTesting(.failed(.network))
    case "installed": home.egOne.applyInstallStateForTesting(.installed(version: "1"))
    default: throw StateError.unknown(label)
    }
    let list = try await registrations(
      home.polish(AIPolishSettingsView(setupModel: model)), afterFirstLayout: afterFirstLayout,
      until: ready)
    if parts.count > 2, parts[2] == "draftKey" {
      #expect(!Set(mapped(list)).contains(.apiKeyClear), "Clear shows for an unsaved key")
    }
    let ids = Set(mapped(list))
    if provider == .none {
      #expect(!ids.contains(.aiPolishProvider), "the provider list shows while off")
    } else if parts.count == 2 {
      for id: SettingsMapID in [.sectionAiPolishModel, .aiPolishProvider, .aiPolishProviderSection]
      {
        #expect(ids.contains(id), "\(label): \(id.rawValue) is missing")
      }
      for id in providerRows[provider] ?? [] {
        #expect(ids.contains(id), "\(label): \(id.rawValue) is missing")
      }
      let own = Set(providerRows[provider] ?? [])
      let leaked = ids.intersection(providerRows.values.flatMap { $0 }).subtracting(own)
      #expect(
        leaked.isEmpty, "\(label): another provider's rows: \(leaked.map(\.rawValue).sorted())")
    }
    return Rendered(
      list: list, destination: .aiPolish, alwaysOnThisPage: alwaysShown(on: .aiPolish))
  }

  /// Each provider's own rows (written from ProviderSetup and the why-use blocks).
  static let providerRows: [LLMProvider: [SettingsMapID]] = [
    .appleIntelligence: [
      .aiPolishWhyUseAppleIntelligence, .aiPolishLinkAboutAppleIntelligence,
      .appleIntelligenceStatus,
    ],
    .egOne: [.aiPolishWhyUseEgOne, .localModelDownload],
    .s1Mini: [
      .aiPolishWhyUseS1Mini, .localModelDownload, .s1Tone, .s1Structure, .s1Context,
    ],
    .openAI: [
      .aiPolishWhyUseOpenAI, .aiPolishLinkOpenAIRateLimits, .openAIAuthMode, .apiKeyOpenAI, .apiKeySave,
      .apiKeyGetKeyLink, .polishModel, .polishModelRefresh,
    ],
    .gemini: [
      .aiPolishWhyUseGemini, .aiPolishLinkGeminiRateLimits, .apiKeyGemini, .apiKeySave,
      .apiKeyGetKeyLink, .polishModel, .polishModelRefresh,
    ],
    .claude: [
      .aiPolishWhyUseClaude, .aiPolishLinkClaudeRateLimits, .apiKeyClaude, .apiKeySave,
      .apiKeyGetKeyLink, .polishModel, .polishModelRefresh,
    ],
  ]

  // MARK: - Dictionary

  static func dictionaryHome() throws -> (Home, CustomWordsCoordinator) {
    let home = try Home()
    let words = CustomWordsCoordinator(
      manager: CustomWordsManager(fileURL: home.directory.appending(path: "custom-words.json")))
    return (home, words)
  }

  static func dictionary(_ label: String) async throws -> Rendered {
    let parts = label.split(separator: ".").map(String.init)
    let tab = try #require(DictionaryTab(rawValue: parts[1]))
    if tab == .yourWords {
      let state = parts[2]
      if state == "searching" {
        // The page's own search state cannot be set from outside; the section is hosted as the
        // page hosts it, opening mid-search.
        let list = try await dictionaryTab(.yourWords, searching: true)
        return Rendered(list: list, destination: .dictionary, alwaysOnThisPage: [])
      }
      let (home, words) = try dictionaryHome()
      if state != "empty" { try await #require(words.add(CustomWord(canonical: "Envious")) == nil) }
      if state == "cardHidden" { home.settings.switchingCardHiddenOnYourWords = true }
      let list = try await registrations(
        AnyView(
          DictionaryPageView(selection: .constant(.yourWords), helpTourWay: .constant(.learns))
            .environment(home.settings).environment(
              words)))
      let always = alwaysShown(on: .dictionary).filter {
        let node = SettingsMap.node($0)
        return node.dictionaryTab == nil || node.dictionaryTab == .yourWords
      }
      return Rendered(list: list, destination: .dictionary, alwaysOnThisPage: always)
    }
    // A third label part picks the Self-Learning row's picture: `dictionary.selfLearning.download` is the
    // state whose row offers an action button, which the default `.unwired` picture never shows.
    // `dictionary.selfLearning.memory` is the state whose learning memory holds a
    // blocked pair, so the Forget row shows (#3975).
    let presentation: LearnFromEditsSettingsPresentation =
      parts.count > 2 && parts[2] == "download"
      ? .init(selection: .unavailable(.noQualifiedArm), judge: .notInstalled) : .unwired
    let list = try await dictionaryTab(
      tab, learnFromPresentation: presentation,
      learnMemoryStored: parts.count > 2 && parts[2] == "memory")
    let strays = mapped(list).filter {
      SettingsMap.node($0).dictionaryTab.map { $0 != tab } ?? false
    }
    #expect(strays.isEmpty, "\(label): another tab's controls: \(strays.map(\.rawValue))")
    return Rendered(
      list: list, destination: .dictionary,
      alwaysOnThisPage: alwaysShown(on: .dictionary, dictionaryTab: tab, includeTabs: false))
  }

  /// One tab's content, hosted as DictionaryPageView hosts it in its pane.
  static func dictionaryTab(
    _ tab: DictionaryTab, searching: Bool = false,
    learnFromPresentation: LearnFromEditsSettingsPresentation = .unwired,
    learnMemoryStored: Bool = false
  ) async throws -> [SettingsMapRegistration] {
    let (home, words) = try Self.dictionaryHome()
    if searching { try await #require(words.add(CustomWord(canonical: "Envious")) == nil) }
    if learnMemoryStored {
      let key = CorrectionPairKey.make(original: "kumala", corrected: "Kwmala")
      await words.learnMemory.recordUndo(key)
      await words.learnMemory.recordUndo(key)
    }
    let content: AnyView =
      switch tab {
      case .yourWords:
        AnyView(
          CustomTermsSection(
            list: CustomTermListProjection(initialQuery: searching ? "envious" : ""),
            dictionaryEnabled: .constant(true)
          ) {
            EmptyView()
          })
      case .vocabularyPacks: AnyView(VocabPacksSection())
      case .selfLearning: AnyView(SelfLearningSection())
      case .contacts: AnyView(ContactsSection())
      case .help: AnyView(DictionaryHelpSection(tourWay: .constant(.learns), openTab: { _ in }))
      }
    return try await Self.registrations(
      try dictionaryEnvironment(
        AnyView(
          ScrollView { LazyVStack(alignment: .leading, spacing: 0) { content } }
            // #5007: tab content sits straight on the page, so draw the page colour behind it
            // as DictionaryPageView does; without it a dark picture shows light text on white.
            .background(Color.stPageBg)
            // As DictionaryPageView tags the tab it draws (#3545).
            .environment(
              \.settingsArrivalContent,
              SettingsArrivalContent(page: .dictionary, dictionaryTab: tab))),
        home: home, words: words, learnFromPresentation: learnFromPresentation))
  }

  /// Everything the Dictionary page's tabs read from the environment, from isolated stores
  /// (shared with the arrival tests that host the real page, #3545).
  static func dictionaryEnvironment(
    _ view: AnyView, home: Home, words: CustomWordsCoordinator,
    learnFromPresentation: LearnFromEditsSettingsPresentation = .unwired
  ) throws -> AnyView {
    let dir = home.directory
    let packs = VocabularyPackManager(
      overridesStore: VocabularyPackOverridesStore(fileURL: dir.appending(path: "overrides.json")),
      defaults: home.defaults)
    let contacts = ContactsImportCoordinator(
      customWords: words,
      stateStore: ImportedContactsStateStore(fileURL: dir.appending(path: "contacts-state.json")))
    let resources = RepoRoot.sourceURL("Sources/EnviousWispr/Resources")
    let checker = LearnedWordCheckerEligibility(
      delivery: ModelDeliveryHome(
        engineMutationScope: .live(
          tryBegin: {
            Issue.record("render tried a model change")
            return false
          }, end: { true },
          wake: {}, onRefused: { _ in }),
        manifestBundle: try #require(Bundle(url: resources)),
        appSupportOverride: dir.appending(path: "delivery", directoryHint: .isDirectory)),
      engines: [
        .egOne(.full): .init(
          base: nil, promptTemplateID: nil,
          runtime: home.egOne, debugThreshold: nil)
      ])
    return AnyView(
      view
        .environment(home.settings).environment(words).environment(packs)
        .environment(contacts).environment(checker)
        .environment(LearnFromEditsAvailability(presentation: learnFromPresentation)))
  }

  // MARK: - Snippets, Keybinds, App Settings, Transcribe a File

  static func snippets(_ label: String) async throws -> Rendered {
    let home = try Home()
    let coordinator = SnippetsCoordinator(
      manager: SnippetsManager(fileURL: home.directory.appending(path: "snippets.json")))
    await coordinator.started()
    let state = label.split(separator: ".").dropFirst().first.map(String.init) ?? ""
    if state == "empty" {
      for snippet in coordinator.vocabulary.snippets { await coordinator.delete(snippet) }
      try #require(coordinator.vocabulary.snippets.isEmpty)
    } else {
      try #require(!coordinator.vocabulary.snippets.isEmpty, "the starters were not seeded")
    }
    if state == "cardHidden" { home.settings.switchingCardHiddenOnSnippets = true }
    let list = try await registrations(
      AnyView(
        SnippetsView(initialQuery: state == "searching" ? "zzz-no-match" : "")
          .environment(coordinator).environment(home.settings)))
    return Rendered(
      list: list, destination: .snippets,
      alwaysOnThisPage: alwaysShown(on: .snippets))
  }

  static func keybindsRender(_ label: String = "keybinds") async throws -> [SettingsMapRegistration]
  {
    let home = try Home()
    let stickyKeysAvailable = label == "keybinds.stickyKeysTap"
    if stickyKeysAvailable { home.settings.recordingMode = .toggle }
    let audio = RouterTestAudioCapture()
    let asr = RouterTestASRManager()
    let store = TranscriptStore(directory: home.directory.appending(path: "history"))
    let recording = LiveRecordingState(
      drivers: DictationDriverRoster(
        parakeet: DictationRuntimeFixtures.makeParakeetDriver(
          audioCapture: audio, asrManager: asr, store: store),
        whisper: DictationRuntimeFixtures.makeWhisperPipeline(audioCapture: audio, store: store)),
      audioCapture: audio, asrManager: asr)
    let runtime = DictationSettingsRenderHarness.idleRuntime(
      settings: home.settings, audio: audio, asr: asr, recording: recording, store: store)
    return try await registrations(
      AnyView(
        KeybindsSettingsView(stickyKeysReader: { stickyKeysAvailable })
          .environment(home.settings).environment(runtime)))
  }

  static func appSettings(_ label: String, withTabStrip: Bool = false) async throws -> Rendered {
    let parts = label.split(separator: ".").map(String.init)
    let tab = try #require(AppSettingsTab(rawValue: parts[1]))
    let state = parts.count > 2 ? parts[2] : ""
    let home = try Home()
    let granted = state != "denied"
    let permissions = PermissionsService(
      accessibilityReader: { granted }, microphoneReader: { granted ? .authorized : .denied },
      openMicrophoneSettings: { _ in },
      initialSnapshot: PermissionsService.Snapshot(
        microphoneStatus: granted ? .authorized : .denied,
        accessibilityGranted: granted),
      flagStore: TestDefaults.permissionFlags())
    var page: AnyView
    switch state {
    case "restartNeeded":
      // The privacy page as App Settings hosts it, in a run that launched with the other
      // crash-report mode.
      let launched = !home.settings.sendCrashReports
      page = AnyView(
        PrivacySettingsView(launchedCrashReports: { launched })
          .environment(\.settingsPR1Density, true)
          // As AppSettingsView tags the tab it draws (#3545).
          .environment(
            \.settingsArrivalContent,
            SettingsArrivalContent(page: .appSettings, appSettingsTab: tab)))
    case "languageChange":
      // The appearance page with an isolated language preference that already chose German.
      let name = "ew.settingsMapLanguage.\(UUID().uuidString)"
      let defaults = try #require(TestDefaults.suite(name))
      let preference = AppLanguagePreference(
        defaults: defaults, domain: name, shipped: ["en", "de"])
      preference.choose("de")
      try #require(preference.choice == "de")
      page = AnyView(
        AppearanceSettingsView(languagePreference: preference)
          .environment(\.settingsPR1Density, true)
          // As AppSettingsView tags the tab it draws (#3545).
          .environment(
            \.settingsArrivalContent,
            SettingsArrivalContent(page: .appSettings, appSettingsTab: tab)))
    default:
      page = AnyView(AppSettingsView(selection: .constant(tab)))
    }
    if withTabStrip {
      // App Settings' real tab strip above the tab's page, as AppSettingsView draws it (#3545).
      let inner = page
      page = AnyView(
        VStack(spacing: 0) {
          SettingsTabStrip(
            items: AppSettingsTab.allCases.map {
              SettingsTabItem(id: $0, icon: $0.icon, label: $0.label, map: $0.mapID)
            }, selection: .constant(tab))
          inner
        })
    }
    let list = try await registrations(
      AnyView(
        page.environment(permissions).environment(home.settings)
          .environment(PillAppearanceModel(settings: home.settings, capability: { .available }))
          .environment(\.settingsNavigate, { _ in })))
    if state.isEmpty || state == "denied" {
      let ids = Set(mapped(list))
      for each in AppSettingsTab.allCases {
        #expect(ids.contains(each.mapID), "\(label): the \(each.rawValue) tab is not registered")
      }
    }
    return Rendered(
      list: list, destination: .appSettings(tab),
      // The restart and language states render the tab's page alone, without the tab strip.
      alwaysOnThisPage: alwaysShown(
        on: .appSettings(tab), includeTabs: state.isEmpty || state == "denied"))
  }

  private enum Unexpected: Error { case work }

  static func transcribeFile() async throws -> Rendered {
    let home = try Home()
    let coordinator = FileImportCoordinator(
      decode: { _ in throw Unexpected.work },
      transcribe: { _, _, _, _ in throw Unexpected.work },
      engineAdmission: .live(lease: EngineLease(), as: .fileImport),
      ensureEngineReady: { _ in .notInstalled },
      beginRun: { _ in
        .init(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .none,
          ollamaModel: nil, polishModel: "", backendType: .parakeet)
      },
      saveToHistory: { _ in throw Unexpected.work },
      updateHistoryRow: { _ in throw Unexpected.work },
      mergeSpeakerFields: { _, _, _, _ in throw Unexpected.work },
      historyRowExists: { _ in false },
      processParts: { _, _, _ in throw Unexpected.work })
    let list = try await registrations(home.polish(TranscribeFileView().environment(coordinator)))
    return Rendered(list: list, destination: .transcribeFile, alwaysOnThisPage: [])
  }

  /// #3972: the EnviousMeet page at rest, with no meetings, on one tab (#4058) with its strip.
  static func meetings(_ label: String) async throws -> Rendered {
    let parts = label.split(separator: ".").map(String.init)
    let tab = try #require(
      MeetingsTab(rawValue: parts.count > 1 ? parts[1] : ""), "\(label) names no tab")
    let variant = parts.count > 2 ? parts[2] : nil
    let (home, delivery, environment) = try meetingsEnvironment(
      summaryProvider: tab == .summaries ? variant : nil,
      liveEngine: tab == .models ? variant : nil)
    // #4443: EG-M on the Summaries tab (.notReady shows Download; .admitted shows Ready + Remove).
    if parts.count > 3, parts[3] == "installed" {
      delivery.applyEGMStateForTesting(.admitted)
    } else if variant == "egM" {
      delivery.applyEGMStateForTesting(.notReady)
    }
    // #4320: the live engine choice loads when the card appears; wait for its language row.
    let ready: ((Set<SettingsMapID>) -> Bool)? =
      tab == .models && variant != nil ? { $0.contains(.meetingLiveWordsLanguage) } : nil
    let list = try await registrations(
      environment(
        AnyView(MeetingsView(selection: .constant(tab), physicalMemoryBytes: 16 * (1 << 30)))),
      until: ready)
    return Rendered(list: list, destination: .meetings(tab), alwaysOnThisPage: [])
  }

  /// What the EnviousMeet page needs around it, with no meetings and its setup finished
  /// (`.meetingSetUp`, #4017); `appleAvailable` is the Live words row's Apple engine (#4105).
  static func meetingsEnvironment(
    appleAvailable: Bool = true, summaryProvider: String? = nil, liveEngine: String? = nil
  ) throws -> (Home, ModelDeliveryHome, (AnyView) -> AnyView) {
    let home = try Home(seed: {
      $0.set(true, forKey: "meetingOnboardingComplete")
      if let summaryProvider { $0.set(summaryProvider, forKey: "meetingSummaryLLMProvider") }
      // #4320: a chosen live engine and language (the render fixture offers "de" and "en").
      if let liveEngine {
        $0.set(liveEngine, forKey: "meetingLiveWordsEngine")
        $0.set("en", forKey: "meetingLiveWordsLanguage")
      }
    })
    let harness = try MeetingCoordinatorTests.Harness()
    let flow = MeetingStartFlow(
      dependencies: .init(
        isSetUp: { true }, captureCallSound: { true }, isExplained: { true }, markExplained: {},
        canStart: { true }, start: { _, _, _ in .notIdle }, microphoneNeedsAsking: { false },
        requestMicrophone: {}, showMeetingPage: {}))
    let transcripts = TranscriptCoordinator(
      store: TranscriptStore(directory: home.directory.appendingPathComponent("meetings-history")),
      emitRenameTelemetry: { _ in }, emitTurnsDisplayedTelemetry: {})
    let row = MeetingLiveWordsRowModel.renderFixture(
      settings: home.settings, appleAvailable: appleAvailable)
    let speakerLabels = MeetingSpeakerLabelsModel.renderFixture()
    let engineRow = MeetingTranscriptEngineRowModel(
      environment: .init(
        settings: home.settings,
        whisperSetup: WhisperSetupService(engineMutationScope: .alwaysAllowedForTesting)))
    let noteApps = NoteAppsModel(
      store: NoteAppsStore(directory: home.directory.appendingPathComponent("note-apps")))
    let resources = RepoRoot.sourceURL("Sources/EnviousWispr/Resources")
    let modelDelivery = ModelDeliveryHome(
      engineMutationScope: .live(
        tryBegin: {
          Issue.record("render tried a model change")
          return false
        }, end: { true },
        wake: {}, onRefused: { _ in }),
      manifestBundle: try #require(Bundle(url: resources)),
      appSupportOverride: home.directory.appending(path: "delivery", directoryHint: .isDirectory),
      deliveryFlagDefaults: home.defaults)
    return (
      home, modelDelivery,
      { view in
        home.polish(
          view.environment(harness.coordinator).environment(flow).environment(transcripts)
            .environment(
              PermissionsService(
                flagStore: TestDefaults.permissionFlags())
            ).environment(NavigationCoordinator())
            .environment(row).environment(engineRow).environment(speakerLabels)
            .environment(modelDelivery).environment(noteApps))
      }
    )
  }

  // MARK: - The fixture

  struct Expected: Decodable {
    let mapped: [String]
    let exempt: [String: Int]
  }

  static func expectedStates() throws -> [String: Expected] {
    let data = try Data(
      contentsOf: RepoRoot.sourceURL("Tests/Fixtures/settings-map/render-states.json"))
    return try JSONDecoder().decode([String: Expected].self, from: data)
  }

  /// One line per state, in the fixture's shape, for review when a state changes.
  static func observed(_ label: String, _ list: [SettingsMapRegistration]) -> String {
    let mapped = Self.mapped(list).map(\.rawValue).sorted()
    let exempt = Dictionary(
      uniqueKeysWithValues: Self.exempt(list).map { ($0.key.rawValue, $0.value) })
    let object: [String: Any] = ["mapped": mapped, "exempt": exempt]
    let data =
      (try? JSONSerialization.data(withJSONObject: [label: object], options: [.sortedKeys]))
      ?? Data()
    return String(decoding: data, as: UTF8.self)
  }

  /// States whose reviewed inventory fixture hosts one tab's content without the page around it.
  /// Their landing is checked on a second render of the whole page in the same state
  /// (`wholePagePlaces`), never on anchors combined from two renders.
  static let tabContentOnlyStates: Set<String> = [
    "dictionary.yourWords.searching", "dictionary.vocabularyPacks", "dictionary.selfLearning",
    "dictionary.selfLearning.memory", "dictionary.contacts", "dictionary.help",
    "appSettings.privacy.restartNeeded",
    "appSettings.appearance.languageChange",
  ]

  /// The content a state label declares: its page, and its tab where the page has tabs.
  static func declaredContent(_ label: String) throws -> SettingsArrivalContent {
    let parts = label.split(separator: ".").map(String.init)
    let page = try #require(SettingsPage(rawValue: parts[0]), "\(label) names no page")
    switch page {
    case .dictation:
      return SettingsArrivalContent(
        page: page, dictationTab: try #require(DictationTab(rawValue: parts[1])))
    case .appSettings:
      return SettingsArrivalContent(
        page: page, appSettingsTab: try #require(AppSettingsTab(rawValue: parts[1])))
    case .dictionary:
      return SettingsArrivalContent(
        page: page, dictionaryTab: try #require(DictionaryTab(rawValue: parts[1])))
    case .meetings:
      return SettingsArrivalContent(
        page: page, meetingsTab: try #require(MeetingsTab(rawValue: parts[1])))
    default:
      return SettingsArrivalContent(page: page)
    }
  }

  /// #3545 T2, every rendered state: each control carries the state's declared tab (or, outside
  /// the tab, its page); and every entry of that tab or page has a rung of its ladder on screen
  /// with the tag the arrival owner reads, so a hidden row still lands on its section or tab.
  static func expectStateLands(
    places: [SettingsMapID: SettingsArrivalContent?], label: String
  ) async throws {
    let content = try declaredContent(label)
    expectTags(places, content: content, label: label)
    if tabContentOnlyStates.contains(label) {
      // The inventory render above is the tab's content alone; landing is checked on the whole
      // page, rendered again in the same state.
      let whole = try await wholePagePlaces(label)
      expectTags(whole, content: content, label: "\(label) (whole page)")
      expectEntriesLand(whole, content: content, label: "\(label) (whole page)")
    } else {
      expectEntriesLand(places, content: content, label: label)
    }
  }

  /// One render of the whole page for a state whose inventory fixture draws only the tab's
  /// content: the real DictionaryPageView for Dictionary states (search seeded through the page's own
  /// input), and for the two App Settings states the same page with App Settings' real tab strip
  /// above it, as AppSettingsView draws it.
  static func wholePagePlaces(_ label: String) async throws -> [SettingsMapID:
    SettingsArrivalContent?]
  {
    let content = try declaredContent(label)
    let sink = RevealSink()
    let view: AnyView
    if let tab = content.dictionaryTab {
      let (home, words) = try dictionaryHome()
      try await #require(words.add(CustomWord(canonical: "Envious")) == nil)
      view = try dictionaryEnvironment(
        AnyView(
          DictionaryPageView(
            selection: .constant(tab), helpTourWay: .constant(.learns),
            initialSearchQuery: label.hasSuffix(".searching") ? "envious" : "")),
        home: home, words: words)
      _ = try await $pageTag.withValue(content.pageOnly) {
        try await $revealSink.withValue(sink) { try await registrations(view) }
      }
    } else {
      _ = try await $pageTag.withValue(content.pageOnly) {
        try await $revealSink.withValue(sink) { try await appSettings(label, withTabStrip: true) }
      }
    }
    return sink.places
  }

  /// The page's fixed controls (the tab strip): the page's tag; every other control: the tab's.
  static func fixedControls(of page: SettingsPage) -> Set<SettingsMapID> {
    switch page {
    case .dictation: Set(DictationTab.allCases.map(\.mapID))
    case .appSettings: Set(AppSettingsTab.allCases.map(\.mapID))
    case .meetings: Set(MeetingsTab.allCases.map(\.mapID))
    case .dictionary: Set(DictionaryTab.allCases.map(\.mapID))
    default: []
    }
  }

  static func expectTags(
    _ places: [SettingsMapID: SettingsArrivalContent?], content: SettingsArrivalContent,
    label: String
  ) {
    let fixed = fixedControls(of: content.page)
    for (id, tag) in places {
      let expected = fixed.contains(id) ? content.pageOnly : content
      #expect(
        tag == .some(expected),
        "\(label): \(id.rawValue) carries \(String(describing: tag)); expected \(expected)")
    }
  }

  static func expectEntriesLand(
    _ places: [SettingsMapID: SettingsArrivalContent?], content: SettingsArrivalContent,
    label: String
  ) {
    for entry in SettingsSearchCatalog.entries {
      guard let request = SettingsSearchRequest(entryID: entry.id) else {
        Issue.record("\(label): \(entry.id) is not a result")
        continue
      }
      guard request.content == content || request.content == content.pageOnly else { continue }
      #expect(!request.ladder.isEmpty, "\(entry.id) has no ladder")
      let lands = request.ladder.contains {
        places[$0.id] == .some(content) || places[$0.id] == .some(content.pageOnly)
      }
      #expect(
        lands, "\(label): \(entry.id) has no rung on screen: \(request.ladder.map(\.id.rawValue))")
    }
  }

  /// #3545 T2, whole pages: each destination rendered as the window renders it (the real
  /// DictationSettingsView, AppSettingsView and DictionaryPageView for every tab; the untabbed pages),
  /// with `page { }`'s tag. Every entry that lives there has a ladder and a rung on screen, tagged
  /// as the arrival owner reads it; every control of a tab carries that tab, the strip the page.
  @Test("every entry lands on its page as the window renders it, for every page and tab")
  func everyEntryLandsOnItsWholePage() async throws {
    typealias Places = [SettingsMapID: SettingsArrivalContent?]
    func render(_ view: AnyView, page: SettingsPage) async throws -> Places {
      let sink = RevealSink()
      _ = try await Self.$pageTag.withValue(SettingsArrivalContent(page: page)) {
        try await Self.$revealSink.withValue(sink) { try await Self.registrations(view) }
      }
      return sink.places
    }
    func rendered(_ label: String, page: SettingsPage) async throws -> Places {
      let sink = RevealSink()
      _ = try await Self.$pageTag.withValue(SettingsArrivalContent(page: page)) {
        try await Self.$revealSink.withValue(sink) { try await Self.render(label) }
      }
      return sink.places
    }
    var pages: [(content: SettingsArrivalContent, places: Places, strip: Set<SettingsMapID>)] = []
    for tab in DictationTab.allCases {
      let view = try await DictationSettingsRenderHarness.page(tab: tab, german: false)
      pages.append(
        (
          SettingsArrivalContent(page: .dictation, dictationTab: tab),
          try await render(view, page: .dictation), Set(DictationTab.allCases.map(\.mapID))
        ))
    }
    for tab in AppSettingsTab.allCases {
      pages.append(
        (
          SettingsArrivalContent(page: .appSettings, appSettingsTab: tab),
          try await rendered("appSettings.\(tab.rawValue)", page: .appSettings),
          Set(AppSettingsTab.allCases.map(\.mapID))
        ))
    }
    for tab in DictionaryTab.allCases {
      let (home, words) = try Self.dictionaryHome()
      try await #require(words.add(CustomWord(canonical: "Envious")) == nil)
      let view = try Self.dictionaryEnvironment(
        AnyView(DictionaryPageView(selection: .constant(tab), helpTourWay: .constant(.learns))),
        home: home, words: words)
      pages.append(
        (
          SettingsArrivalContent(page: .dictionary, dictionaryTab: tab),
          try await render(view, page: .dictionary),
          Set(DictionaryTab.allCases.map(\.mapID))
        ))
    }
    for tab in MeetingsTab.allCases {
      pages.append(
        (
          SettingsArrivalContent(page: .meetings, meetingsTab: tab),
          try await rendered("meetings.\(tab.rawValue)", page: .meetings),
          Set(MeetingsTab.allCases.map(\.mapID))
        ))
    }
    let untabbed: [(String, SettingsPage)] = [
      ("keybinds", .keybinds), ("snippets", .snippets), ("transcribeFile", .transcribeFile),
      ("aiPolish.off", .aiPolish), ("aiPolish.openAI", .aiPolish),
    ]
    for (label, page) in untabbed {
      pages.append((SettingsArrivalContent(page: page), try await rendered(label, page: page), []))
    }
    for (content, places, strip) in pages {
      #expect(!places.isEmpty, "\(content): nothing rendered")
      for (id, tag) in places {
        let want = strip.contains(id) ? content.pageOnly : content
        #expect(tag == want, "\(content): \(id.rawValue) carries \(String(describing: tag))")
      }
      for entry in SettingsSearchCatalog.entries {
        let request = try #require(
          SettingsSearchRequest(entryID: entry.id), "\(entry.id) is a result")
        // The entry's own tab, or a page-level entry of this page.
        guard request.content == content || request.content == content.pageOnly else { continue }
        #expect(!request.ladder.isEmpty, "\(entry.id) has no ladder")
        let lands = request.ladder.contains {
          places[$0.id] == .some(content) || places[$0.id] == .some(content.pageOnly)
        }
        #expect(
          lands,
          "\(content): \(entry.id) has no rung on screen: \(request.ladder.map(\.id.rawValue))")
      }
    }
  }

  @Test("each state registers exactly what the reviewed fixture lists", arguments: stateLabels)
  func state(label: String) async throws {
    _ = SettingsMap.takeRecordedFaults()
    let reveals = RevealSink()
    let page = try #require(
      SettingsPage(rawValue: String(label.split(separator: ".")[0])), "\(label) names no page")
    let rendered = try await Self.$pageTag.withValue(SettingsArrivalContent(page: page)) {
      try await Self.$revealSink.withValue(reveals) { try await Self.render(label) }
    }
    // A Release test run does not stop on a wiring fault; it is recorded instead.
    #expect(SettingsMap.takeRecordedFaults() == [], "\(label): Settings Map wiring faults")
    try await Self.expectStateLands(places: reveals.places, label: label)
    // Every mapped control is a place a search can land on, so the page's arrival owner must see
    // it. A registration drawn inside another one was hidden by it, and choosing that result
    // stopped a Debug build (#3545).
    let reachable = Set(Self.mapped(rendered.list))
    #expect(
      reveals.ids == reachable,
      "\(label): search cannot land on \(reachable.subtracting(reveals.ids).map(\.rawValue).sorted()); lands on unregistered \(reveals.ids.subtracting(reachable).map(\.rawValue).sorted())"
    )
    print("MAP-STATE \(Self.observed(label, rendered.list))")
    Self.checkCommon(
      rendered.list, on: rendered.destination, label: label,
      allowEmpty: label == "dictionary.vocabularyPacks")
    Self.expectShown(rendered.alwaysOnThisPage, in: rendered.list, label: label)
    let expected = try #require(try Self.expectedStates()[label], "\(label) is not in the fixture")
    let mapped = Set(Self.mapped(rendered.list).map(\.rawValue))
    let want = Set(expected.mapped)
    #expect(
      mapped == want,
      "\(label): new \(mapped.subtracting(want).sorted()); missing \(want.subtracting(mapped).sorted())"
    )
    let exempt = Dictionary(
      uniqueKeysWithValues: Self.exempt(rendered.list).map { ($0.key.rawValue, $0.value) })
    // #4473: the EG-1 size cards show no low-memory note (the cards mark a size that is tight
    // on this Mac themselves), so the expectation no longer depends on the test Mac's memory.
    let wantExempt = expected.exempt
    #expect(exempt == wantExempt, "\(label): exemptions \(exempt)")
  }

  /// Choosing a local model while a cloud provider's key row is on screen. The leaving row's
  /// "get a key" link once read the NEW provider, which has no key page, and stopped the app
  /// (live check 2026-10-06, OpenAI to EG-1).
  @Test("switching from a cloud provider to a local model shows the local model's rows")
  func cloudToLocalSwitch() async throws {
    let home = try Home(provider: .openAI)
    _ = SettingsMap.takeRecordedFaults()
    let list = try await Self.registrations(
      home.polish(AIPolishSettingsView(setupModel: ProviderSetupModel())),
      afterFirstLayout: { home.settings.llmProvider = .egOne },
      until: { $0.contains(.aiPolishWhyUseEgOne) })
    let ids = Set(Self.mapped(list))
    #expect(!ids.contains(.apiKeyGetKeyLink), "the cloud key link stayed after the switch")
    #expect(!ids.contains(.apiKeyOpenAI), "the OpenAI key row stayed after the switch")
    #expect(SettingsMap.takeRecordedFaults() == [], "Settings Map wiring faults during the switch")
  }

  @Test("the fixture names exactly the rendered states")
  func fixtureCoversTheMatrix() throws {
    #expect(Set(try Self.expectedStates().keys) == Set(Self.stateLabels))
  }

  // MARK: - Every landing place

  @Test("every place a search can land on is shown by some state")
  func everyTargetRenders() throws {
    let states = try Self.expectedStates()
    let shown = Set(states.values.flatMap(\.mapped))
    let targets = Set(SettingsMap.nodes.compactMap(\.target).map(\.rawValue))
    let unseen = targets.subtracting(shown)
    #expect(
      unseen.isEmpty, "targets without exposing-state render proof: \(unseen.sorted())")
    for node in SettingsMap.nodes {
      guard let last = node.fallbacks.last else { continue }
      #expect(shown.contains(last.rawValue), "\(node.id.rawValue): last fallback never renders")
    }
  }

}
