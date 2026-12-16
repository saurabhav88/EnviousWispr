import EnviousWisprCore
import EnviousWisprLlamaEngine
import EnviousWisprLocalPolish
import Foundation
import Testing
import EnviousWisprPipeline

@testable import EnviousWisprAppKit
@testable import EnviousWisprLLM
@testable import EnviousWisprServices

/// Switching between the two bundled engines (#2649). The coordinator orders
/// requests by an intent stamp, and the stamps are claimed synchronously while
/// the requests run in separate tasks. So the number of stamps a switch claims
/// IS the behaviour: a redundant stop after the start claims a later stamp
/// that, delivered first, refuses the start and leaves both engines off. When
/// this fails, the user switches back to EG-1 and polish silently stops until
/// they touch the setting again.
@MainActor
@Suite("PipelineSettingsSync local-engine switch (#2649)", .tags(.productOutcome, .localParallel))
struct PipelineSettingsSyncLocalEngineSwitchTests {

  private func makeSync(
    selection: (@MainActor (LocalPolishModelID, String?) async -> LearnedWordCheckerSelection)? =
      nil,
    importPin: @escaping @MainActor () -> LocalPolishModelID? = { nil },
    summaryPin: @escaping @MainActor () -> LocalPolishModelID? = { nil }
  ) -> (PipelineSettingsSync, SettingsManager, LocalPolishServerCoordinator,
    KernelDictationDriver, KernelDictationDriver) {
    let audio = RouterTestAudioCapture()
    let asr = RouterTestASRManager()
    let store = DictationRuntimeFixtures.tempStore()
    let pipeline = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisperDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: store)
    let settings = SettingsManager(
      defaults: TestDefaults.suite("SM-2649-switch-\(UUID().uuidString)")!)
    // One coordinator shared by both runtimes, exactly as the app wires it.
    // No manifest and no binary: `activateAndProbe` returns before claiming a
    // stamp, so every stamp counted below is a STOP.
    let coordinator = LocalPolishServerCoordinator()
    let egOne = LocalPolishRuntime(
      manifest: nil, serverBinaryURL: nil, delivery: nil,
      engine: TestLocalPolishEngine(), coordinator: coordinator,
      modelID: .egOne)
    let s1Mini = LocalPolishRuntime(
      manifest: nil, serverBinaryURL: nil, delivery: nil,
      engine: LlamaServerEngine(), coordinator: coordinator,
      modelID: .s1Mini)
    let sync = PipelineSettingsSync(
      drivers: DictationDriverRoster(parakeet: pipeline, whisper: whisperDriver),
      audioCapture: audio,
      asrManager: asr,
      hotkeyService: HotkeyService(effects: RecordingDesktopHotkeyEffects()), cloudModelList: { nil },
      egOneRuntime: egOne,
      s1MiniRuntime: s1Mini,
      checkerSelectionProvider: selection,
      ollamaRemotenessLookup: { _ in nil },
      importPinnedLocalModel: importPin,
      summaryPinnedLocalModel: summaryPin
    )
    return (sync, settings, coordinator, pipeline, whisperDriver)
  }

  /// Stamps claimed by a switch, measured as the gap between two probe claims.
  private func stampsClaimed(
    by body: () -> Void, on coordinator: LocalPolishServerCoordinator
  ) -> Int {
    let before = coordinator.claimIntent()
    body()
    let after = coordinator.claimIntent()
    return after - before - 1
  }

  /// #4473: when this fails, a file import running on one EG-1 size loses its server in the
  /// middle of a file because the user selected EG-1 (another size) for dictation.
  @Test("an import frozen on another EG-1 size pins the engine: selecting EG-1 stops nothing")
  func anImportOnAnotherSizeDefersTheSwitch() {
    var imported: LocalPolishModelID? = .egOne(.mini)
    let (sync, settings, coordinator, _, _) = makeSync(importPin: { imported })
    settings.llmProvider = .s1Mini
    sync.applyInitialSettings(settings)
    #expect(sync.pinnedLocalModel() == .egOne(.mini))
    #expect(sync.pinnedLocalProvider() == .egOne)
    let held = stampsClaimed(
      by: {
        settings.llmProvider = .egOne
        sync.handleSettingChanged(.llmProvider, settings: settings)
      }, on: coordinator)
    #expect(held == 0, "the pinned size is not the selected one: the change waits")
    // The control: with the import over, the same selection stops the outgoing engine.
    imported = nil
    let released = stampsClaimed(
      by: { sync.retryDeferredEGOneDeactivation(settings: settings) }, on: coordinator)
    #expect(released > 0)
  }

  /// #4319: an EnviousMeet summary holding EG-1 pins it like an import: a switch away claims
  /// no stop until the summary ends, and an import's pin is read first.
  @Test("a summary holding EG-1 pins it: a switch away stops nothing; an import pin wins")
  func summaryPinDefersTheStop() {
    var summary: LocalPolishModelID? = .egOne
    var imported: LocalPolishModelID?
    let (sync, settings, coordinator, _, _) = makeSync(
      importPin: { imported }, summaryPin: { summary })
    settings.llmProvider = .egOne
    sync.applyInitialSettings(settings)
    #expect(sync.pinnedLocalProvider() == .egOne)
    let held = stampsClaimed(
      by: {
        settings.llmProvider = .claude
        sync.handleSettingChanged(.llmProvider, settings: settings)
      }, on: coordinator)
    #expect(held == 0, "nothing is stopped under a summary")
    imported = .s1Mini
    #expect(sync.pinnedLocalProvider() == .s1Mini, "the import's pin is read first")
    imported = nil
    summary = nil
    let released = stampsClaimed(
      by: { sync.retryDeferredEGOneDeactivation(settings: settings, forceReconciliation: true) },
      on: coordinator)
    #expect(released == 2, "after the summary both engines are stopped, one stamp each")
  }

  /// #3853: when this fails, a user who picks "Unload polish model after" keeps the old idle time
  /// until the next relaunch (the helpers are launched with the stale value), or a user who goes
  /// back to Never keeps a helper that still sleeps.
  @Test("a change of the polish unload choice reaches the value both engines launch with")
  func polishUnloadChoiceUpdatesTheLaunchValue() async {
    let (sync, settings, _, _, _) = makeSync()
    let launchValue = LocalPolishSleepIdleSetting(seconds: nil)
    sync.localPolishSleepIdle = launchValue
    settings.llmProvider = .egOne
    sync.applyInitialSettings(settings)
    for (policy, seconds) in LocalPolishSleepIdleTests.expectedSeconds {
      settings.localPolishUnloadPolicy = policy
      sync.handleSettingChanged(.localPolishUnloadPolicy, settings: settings)
      // The value moves after the engine's lifecycle is read, so wait for it.
      #expect(await waitUntil { launchValue.seconds == seconds }, "\(policy)")
    }
    // The speech model's choice is a different setting and leaves the launch value alone.
    settings.localPolishUnloadPolicy = .fiveMinutes
    sync.handleSettingChanged(.localPolishUnloadPolicy, settings: settings)
    settings.modelUnloadPolicy = .never
    sync.handleSettingChanged(.modelUnloadPolicy, settings: settings)
    #expect(await waitUntil { launchValue.seconds == 300 })
    #expect(launchValue.seconds == 300)
  }

  /// #3853 (Codex review): the idle time is part of the launch. Changing it while a take, import
  /// or summary holds the SELECTED engine must wait, or the relaunch skips that take's polish.
  @Test("a change of the polish unload choice under a pin on the selected model waits for the pin")
  func polishUnloadChoiceWaitsForAPin() async {
    var summary: LocalPolishModelID? = .egOne
    let (sync, settings, _, _, _) = makeSync(summaryPin: { summary })
    let launchValue = LocalPolishSleepIdleSetting(seconds: nil)
    sync.localPolishSleepIdle = launchValue
    settings.llmProvider = .egOne
    sync.applyInitialSettings(settings)
    settings.localPolishUnloadPolicy = .fiveMinutes
    sync.handleSettingChanged(.localPolishUnloadPolicy, settings: settings)
    #expect(launchValue.seconds == nil, "the launch value must not move under a pin")
    // The pin ends: the deferred reconciliation applies the choice.
    summary = nil
    sync.retryDeferredEGOneDeactivation(settings: settings)
    #expect(await waitUntil { launchValue.seconds == 300 })
  }

  @Test("switching S1-mini to EG-1 stops S1-mini exactly once")
  func switchClaimsOneStop() {
    let (sync, settings, coordinator, _, _) = makeSync()
    settings.llmProvider = .s1Mini
    sync.applyInitialSettings(settings)

    let stamps = stampsClaimed(
      by: {
        settings.llmProvider = .egOne
        sync.handleSettingChanged(.llmProvider, settings: settings)
      }, on: coordinator)
    // One stop for the outgoing engine. Two would be the redundant second-pass
    // stop that can outrank the start; zero would mean nothing was stopped.
    #expect(stamps == 1)
  }

  @Test("switching EG-1 to S1-mini stops EG-1 exactly once")
  func switchBackClaimsOneStop() {
    let (sync, settings, coordinator, _, _) = makeSync()
    settings.llmProvider = .egOne
    sync.applyInitialSettings(settings)

    let stamps = stampsClaimed(
      by: {
        settings.llmProvider = .s1Mini
        sync.handleSettingChanged(.llmProvider, settings: settings)
      }, on: coordinator)
    #expect(stamps == 1)
  }

  /// Two-way control on the instrument: a switch to a NON-local provider stops
  /// both engines, one stamp each, so the counter is demonstrably counting stops.
  @Test("switching to a cloud provider stops both engines, one stamp each")
  func cloudSwitchStopsBoth() {
    let (sync, settings, coordinator, _, _) = makeSync()
    settings.llmProvider = .egOne
    sync.applyInitialSettings(settings)

    let stamps = stampsClaimed(
      by: {
        settings.llmProvider = .openAI
        sync.handleSettingChanged(.llmProvider, settings: settings)
      }, on: coordinator)
    #expect(stamps == 2)
  }

  /// #3105: selecting an engine no longer fetches its word check (the installed
  /// base's launch and admission do, in `WisprBootstrapper`); settings only hands
  /// both drivers the one selection owner, on launch and on every switch.
  @Test("launch and every engine switch hand both drivers the checker selection")
  func checkerSelectionReachesBothDrivers() async {
    let (sync, settings, _, parakeet, whisperDriver) = makeSync(
      selection: { _, _ in .init(absence: .adapterDownloading) })
    settings.llmProvider = .egOne
    sync.applyInitialSettings(settings)
    let first = await parakeet.learnedWordCheck.selectionProvider?(.egOne, "en")
    let second = await whisperDriver.learnedWordCheck.selectionProvider?(.egOne, "en")
    #expect(first?.absence == .adapterDownloading)
    #expect(second?.absence == .adapterDownloading)
    for provider in [
      LLMProvider.s1Mini, .appleIntelligence, .openAI, .gemini, .claude, .ollama, .none,
    ] {
      settings.llmProvider = provider
      sync.handleSettingChanged(.llmProvider, settings: settings)
      let selection = await parakeet.learnedWordCheck.selectionProvider?(
        .singleModel(for: provider), "de")
      #expect(selection?.absence == .adapterDownloading)
    }
  }
}
