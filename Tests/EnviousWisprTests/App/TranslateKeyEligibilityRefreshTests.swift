import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing
import os

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit

/// #5005 §3.9: choosing a hosted Ollama model the cached list does not know yet asks Ollama once,
/// with Settings closed, and the Record and translate key comes alive when the answer lands.
///
/// When this fails, a person who picks a hosted Ollama model sees Record and translate stay greyed
/// (and the key do nothing) until some later app activation happens to refresh the list: the
/// dictation setup monitor, told about the same model change, cancels the shared off-page probe as
/// a question about the old model. The fanout must let the monitor cancel first and only then let
/// the eligibility ask.
@MainActor
@Suite(
  "Record and translate: a model change's Ollama refresh survives the setup monitor (#5005)",
  .tags(.productOutcome))
struct TranslateKeyEligibilityRefreshTests {
  private nonisolated static let hostedModel = "gpt-oss:120b-cloud"

  /// The probes the eligibility asked for, and how many actually reached Ollama.
  @MainActor
  private final class RefreshRecord {
    var tasks: [Task<Void, Never>] = []
    var probesRun = 0
  }

  private struct World {
    let settings: SettingsManager
    let ollama: OllamaSetupService
    let coordinator: SetupCoordinator
    let monitors: PolishSetupMonitorHolder
    let monitor: PolishSetupMonitor
    let eligibility: TranslateKeyEligibility
    let record: RefreshRecord
    let changes: AsyncStream<Bool>
  }

  /// The app's wiring with a fake Ollama daemon that lists `hostedModel` as hosted (a non-empty
  /// `remote_host`): the real `SetupCoordinator` single-flight refresh, a real dictation setup
  /// monitor sharing it, and a real eligibility asking it. Starts on Apple Intelligence (greyed),
  /// with the monitor already holding that configuration, as a running app's does.
  private static func makeWorld() -> World {
    let name = "ew.translateKeyRefresh." + UUID().uuidString
    let suite = TestDefaults.suite(name)!
    suite.removePersistentDomain(forName: name)
    let settings = SettingsManager(defaults: suite)
    settings.llmProvider = .appleIntelligence

    let ollama = OllamaSetupService(
      cloudCatalogClient: OllamaCloudCatalogClient(),
      localDaemonTransport: { request in
        let json: [String: Any] = [
          "models": [["name": Self.hostedModel, "remote_host": "https://ollama.com:443"]]
        ]
        return (
          try JSONSerialization.data(withJSONObject: json),
          HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
      })
    let record = RefreshRecord()
    let coordinator = SetupCoordinator(
      asrManager: RouterTestASRManager(),
      whisperSetup: WhisperSetupService(
        engineMutationScope: .alwaysAllowedForTesting, readAvailability: { .notDownloaded }),
      setupStateReader: { .notDownloaded }, preloadAction: {},
      ollamaStatusProbe: { _ in
        record.probesRun += 1
        await ollama.refreshDownloadedModels()
      },
      ollamaSetup: ollama)

    let monitor = PolishSetupMonitor(
      readInputs: {
        PolishSetupInputs(
          onboardingComplete: true,
          configuration: PolishSetupConfiguration(
            provider: settings.llmProvider, model: settings.effectiveLLMModel,
            credentialRevision: nil),
          facts: Self.facts, ollamaLastCommitAt: ollama.lastCommitAt)
      },
      ollamaRefresh: OllamaOffPageRefresh(
        requestOnce: { coordinator.requestOffPageOllamaRefresh() },
        cancel: { coordinator.cancelOffPageOllamaRefresh() }))
    // The monitor has reconciled the current (Apple Intelligence) configuration already.
    monitor.configurationOrEligibilityChanged()
    let monitors = PolishSetupMonitorHolder()
    monitors.monitor = monitor

    let eligibility = TranslateKeyEligibility(
      settings: settings, ollama: ollama,
      requestOllamaRefresh: {
        if let task = coordinator.requestOffPageOllamaRefresh() { record.tasks.append(task) }
      })
    let (changes, continuation) = AsyncStream.makeStream(of: Bool.self)
    eligibility.onChange = { continuation.yield($0) }
    eligibility.start()
    return World(
      settings: settings, ollama: ollama, coordinator: coordinator, monitors: monitors,
      monitor: monitor, eligibility: eligibility, record: record, changes: changes)
  }

  private static let facts = PolishSetupFacts(
    egOneInstall: .installed(version: "1.2"), egOneHealth: .green,
    s1MiniInstall: .installed(version: "1"), s1MiniHealth: .green,
    appleStatus: .available, appleFailureReasons: [], appleIsChecking: false,
    validationProvider: nil, cloudValidation: .idle,
    credentialRevisions: [:], cloudVerdicts: [:],
    openAIKeySaved: true, geminiKeySaved: true, claudeKeySaved: true,
    ollamaSetup: .ready, ollamaModel: .installed)

  /// The person picks the hosted model: provider and model change, each fanned out as the app does.
  private static func chooseHostedOllama(
    in world: World, fanOut: (SettingsManager.SettingKey) -> Void
  ) {
    world.settings.ollamaModel = hostedModel
    fanOut(.ollamaModel)
    world.settings.llmProvider = .ollama
    fanOut(.llmProvider)
  }

  /// The first `true` the eligibility publishes; nil if none arrives before the deadline.
  private static func becameEligible(_ changes: AsyncStream<Bool>, within seconds: Double) async
    -> Bool?
  {
    await withTaskGroup(of: Bool?.self) { group in
      group.addTask {
        for await eligible in changes where eligible { return true }
        return nil
      }
      group.addTask {
        // deadline-fallback: a lost refresh fails the test instead of hanging it.
        try? await Task.sleep(for: .seconds(seconds))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }

  @Test("the app's fanout order: the refresh runs and the hosted model makes the key eligible")
  func refreshSurvivesTheMonitor() async throws {
    let world = Self.makeWorld()
    #expect(world.eligibility.isEligible == false, "starts greyed on Apple Intelligence")
    #expect(
      TranslationAvailability.ollamaHosting(of: Self.hostedModel, in: world.ollama) == .unknown,
      "the model is not in the cached list yet")

    Self.chooseHostedOllama(in: world) { key in
      TranslateKeyEligibility.settingChanged(
        key, monitors: world.monitors, eligibility: world.eligibility)
    }

    #expect(!world.record.tasks.isEmpty, "the eligibility asked for the refresh")
    for task in world.record.tasks { await task.value }
    #expect(world.record.probesRun == 1, "exactly one probe reached Ollama")
    #expect(
      TranslationAvailability.ollamaHosting(of: Self.hostedModel, in: world.ollama) == .hosted)
    #expect(await Self.becameEligible(world.changes, within: 5) == true)
    #expect(world.eligibility.isEligible)
  }

  /// The control that makes the case above mean something: the order this fixes. Asked before the
  /// monitor reconciles the same change, the probe is cancelled before it runs and the key stays
  /// greyed.
  @Test("asked before the monitor cancels, the refresh is lost (the order this guards)")
  func refreshAskedFirstIsCancelled() async throws {
    let world = Self.makeWorld()
    Self.chooseHostedOllama(in: world) { key in
      world.eligibility.settingChanged(key)
      world.monitors.settingChanged(key)
    }
    #expect(!world.record.tasks.isEmpty, "the eligibility asked for the refresh")
    for task in world.record.tasks { await task.value }
    #expect(world.record.probesRun == 0, "the monitor cancelled the probe before it ran")
    #expect(
      TranslationAvailability.ollamaHosting(of: Self.hostedModel, in: world.ollama) == .unknown)
    #expect(world.eligibility.isEligible == false)
  }

  @Test("the eligibility waiter gives up when nothing is published")
  func waiterGivesUp() async {
    let (changes, continuation) = AsyncStream.makeStream(of: Bool.self)
    continuation.yield(false)
    #expect(await Self.becameEligible(changes, within: 0.2) == nil)
    continuation.finish()
  }
}

/// #5005, #5419: Ollama's server may answer long after EnviousWispr starts, and the person may never
/// bring EnviousWispr forward. A follow-up keeps asking until Ollama answers, then stops.
@MainActor
@Suite("Record and translate: a hosted Ollama model is resolved after a late Ollama start (#5005)",
  .tags(.productOutcome))
struct TranslateKeyEligibilityFollowUpTests {
  private nonisolated static let hostedModel = "gpt-oss:120b-cloud"

  private final class Record: Sendable {
    let asks = OSAllocatedUnfairLock(initialState: 0)
    let waits = OSAllocatedUnfairLock<[Duration]>(initialState: [])
  }

  /// An answer records "Ollama was ready" in the shared defaults; put the old value back.
  private static func withRestoredLastKnownReady(_ body: () async throws -> Void) async rethrows {
    let key = "OllamaSetupService.lastKnownReady"
    let prior = UserDefaults.standard.object(forKey: key)
    defer {
      if let prior {
        UserDefaults.standard.set(prior, forKey: key)
      } else {
        UserDefaults.standard.removeObject(forKey: key)
      }
    }
    try await body()
  }

  /// Ollama selected with a model the cached list does not know. Its server refuses until the
  /// `answersOn`-th ask, then lists only the hosted model. Waits return at once.
  private static func make(answersOn: Int, model: String = hostedModel, provider: LLMProvider = .ollama)
    -> (TranslateKeyEligibility, Record)
  {
    let name = "ew.translateKeyFollowUp." + UUID().uuidString
    let suite = TestDefaults.suite(name)!
    suite.removePersistentDomain(forName: name)
    let settings = SettingsManager(defaults: suite)
    settings.ollamaModel = model
    settings.llmProvider = provider
    let record = Record()
    let ollama = OllamaSetupService(
      cloudCatalogClient: OllamaCloudCatalogClient(),
      localDaemonTransport: { request in
        let ask = record.asks.withLock { $0 += 1; return $0 }
        guard ask >= answersOn else { throw URLError(.cannotConnectToHost) }
        let json: [String: Any] = [
          "models": [["name": Self.hostedModel, "remote_host": "https://ollama.com:443"]]
        ]
        return (
          try JSONSerialization.data(withJSONObject: json),
          HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
      })
    let eligibility = TranslateKeyEligibility(
      settings: settings, ollama: ollama,
      requestOllamaRefresh: {},
      sleep: { wait in record.waits.withLock { $0.append(wait) } })
    return (eligibility, record)
  }

  @Test("Ollama answering after the short asks still makes the key usable, with no activation")
  func lateOllamaResolves() async throws {
    try await Self.withRestoredLastKnownReady {
      let late = TranslateKeyEligibility.followUpFastAsks + 3
      let (eligibility, record) = Self.make(answersOn: late)
      let task = try #require(eligibility.renewFollowUp())
      _ = try await BoundedWait.result(of: task)
      #expect(record.asks.withLock { $0 } == late, "asked until the server answered, and no more")
      #expect(
        record.waits.withLock { $0 }
          == Array(repeating: .seconds(3), count: 10) + Array(repeating: .seconds(30), count: 3))
      eligibility.recompute()
      #expect(eligibility.isEligible)
      #expect(eligibility.renewFollowUp() == nil, "nothing left to ask once resolved")
    }
  }

  @Test("an answer without the selected model stops the asks")
  func answerWithoutModelStops() async throws {
    try await Self.withRestoredLastKnownReady {
      let (eligibility, record) = Self.make(answersOn: 2, model: "not-installed:cloud")
      let task = try #require(eligibility.renewFollowUp())
      _ = try await BoundedWait.result(of: task)
      #expect(record.asks.withLock { $0 } == 2)
      #expect(eligibility.isEligible == false)
    }
  }

  @Test("no follow-up without an Ollama model to ask about", arguments: [
    (LLMProvider.openAI, hostedModel), (.ollama, " "),
  ])
  func noFollowUp(provider: LLMProvider, model: String) {
    let (eligibility, record) = Self.make(answersOn: 1, model: model, provider: provider)
    #expect(eligibility.renewFollowUp() == nil)
    #expect(record.asks.withLock { $0 } == 0)
  }
}
