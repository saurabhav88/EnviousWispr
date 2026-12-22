import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprPipeline
@testable import EnviousWisprStorage

/// PR10 of #763 — behavior tests for `HotkeyController`.
///
/// Most callback-firing paths require driving real Carbon hotkey events
/// through the live `HotkeyService`, which isn't possible in a unit test.
/// These tests verify what is mechanically verifiable:
///   - `install()` wires all six callbacks on the shared `HotkeyService`.
///   - `install()` pushes the initial recordingMode + key codes + modifiers.
///   - Live `PipelineSettingsSync` updates flow through to the same shared
///     `HotkeyService` instance that HotkeyController wired (the SHARED-INSTANCE
///     premise from Codex grounded review round 1).
@MainActor
@Suite struct HotkeyControllerInstallTests {

  static func makeFixture(
    audio: RouterTestAudioCapture = RouterTestAudioCapture(),
    settings: SettingsManager = SettingsManager(),
    effects: RecordingDesktopHotkeyEffects = RecordingDesktopHotkeyEffects(),
    stickyKeysReader: @escaping @Sendable () -> Bool = { StickyKeysStatus.isOn },
    duringRecoveryArm: (@MainActor () async -> Void)? = nil
  ) -> (
    controller: HotkeyController,
    hotkeyService: HotkeyService,
    starter: RecordingStarter,
    finalizer: RecordingFinalizer,
    settings: SettingsManager,
    settingsSync: PipelineSettingsSync,
    engineLease: EngineLease,
    turnLog: TurnLogSink,
    asr: RouterTestASRManager,
    kernelDriver: KernelDictationDriver
  ) {
    let asr = RouterTestASRManager()
    let store = DictationRuntimeFixtures.tempStore()
    let pipeline = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisperKernelDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: store)
    let overlay = OverlayTestDouble.headlessDirector()
    // #3973 C1: an answered microphone, so a start press is not turned into macOS's prompt.
    let permissions = PermissionsService(
      microphoneReader: { .authorized }, flagStore: TestDefaults.permissionFlags())
    let hotkey = HotkeyService(effects: effects, stickyKeysReader: stickyKeysReader)
    let settingsSync = PipelineSettingsSync(
      drivers: DictationDriverRoster(parakeet: pipeline, whisper: whisperKernelDriver),
      audioCapture: audio,
      asrManager: asr,
      hotkeyService: hotkey, cloudModelList: { nil },
      // #1914: required, no default. These suites do not exercise eviction, so
      // "absent from the catalog" is the honest answer — and it is the
      // fail-open one, preserving today's local-eviction behaviour.
      ollamaRemotenessLookup: { _ in nil }
    )
    let lockBox = TestRecordingLockedBox()
    let lockAccess = DictationLifecycleCoordinator.RecordingLockedAccess(
      get: { lockBox.isLocked },
      set: { lockBox.isLocked = $0 }
    )
    let hcr = HeartControlRecovery(
      hideOverlay: { overlay.dismissCurrent(.announced) },
      setLocked: { locked in lockAccess.set(locked) },
      backend: { "parakeet" }
    )
    // #3973 C1: a real lease and one shared request owner, so the waiting-press rows can hold
    // the engine as a meeting and reach the owner through the installed callbacks.
    let engineLease = EngineLease()
    let engineAdmission = EngineAdmissionAccess.live(lease: engineLease, as: .dictation)
    let turnLog = TurnLogSink()
    let pendingRequests = PendingDictationRequests(
      access: engineAdmission, log: { turnLog.append($0) })
    let finalizer = RecordingFinalizer(
      drivers: DictationDriverRoster(parakeet: pipeline, whisper: whisperKernelDriver),
      asrManager: asr,
      recordingOverlay: overlay,
      heartControlRecovery: hcr,
      recordingLockedAccess: lockAccess,
      languageSuggestionPresenter: nil,
      pendingRequests: pendingRequests,
      abandonPendingStart: { audio.abandonPendingStart() }
    )
    let starter = RecordingStarter(
      audioCapture: audio,
      asrManager: asr,
      drivers: DictationDriverRoster(parakeet: pipeline, whisper: whisperKernelDriver),
      settings: settings,
      permissions: permissions,
      recordingOverlay: overlay,
      heartControlRecovery: hcr,
      recordingLockedAccess: lockAccess,
      lastUserStopAccess: finalizer.lastUserStopAccess,
      lastRecordingResult: LastRecordingResult(),
      dictationLifecycleCoordinator: nil,
      // #3973 C1: a recovery arm that lets a row act while start-up is parked after the wait.
      recovery: RecordingStarter.RecoveryAccess(
        makeDirective: { _, _, _, _, _, _ in
          await duringRecoveryArm?()
          return nil
        },
        cleanupArm: { _ in }, isRecovering: { false }, offerDiscardForBlockedStart: { nil }),
      engineAdmission: engineAdmission,
      pendingRequests: pendingRequests
    )
    let controller = HotkeyController(
      hotkeyService: hotkey,
      starter: starter,
      finalizer: finalizer,
      settings: settings
    )
    return (
      controller, hotkey, starter, finalizer, settings, settingsSync, engineLease, turnLog, asr,
      pipeline
    )
  }

  @Test func installWiresAllSixCallbacks() {
    let fx = Self.makeFixture()
    // No callbacks installed pre-install.
    #expect(fx.hotkeyService.onToggleRecording == nil)
    #expect(fx.hotkeyService.onStartRecording == nil)
    #expect(fx.hotkeyService.onStopRecording == nil)
    #expect(fx.hotkeyService.onCancelRecording == nil)
    #expect(fx.hotkeyService.onIsProcessing == nil)
    #expect(fx.hotkeyService.onLockRequested == nil)

    fx.controller.install()

    #expect(fx.hotkeyService.onToggleRecording != nil)
    #expect(fx.hotkeyService.onStartRecording != nil)
    #expect(fx.hotkeyService.onStopRecording != nil)
    #expect(fx.hotkeyService.onCancelRecording != nil)
    #expect(fx.hotkeyService.onIsProcessing != nil)
    #expect(fx.hotkeyService.onLockRequested != nil)
  }

  /// #5005 §3.9 R3-4: install wires the session-scoped stop a Translate take uses when it loses
  /// eligibility (the guard that it ends only its own running session is service-tested).
  @Test func installWiresTheOwnedTranslateStop() {
    let fx = Self.makeFixture()
    #expect(fx.hotkeyService.onStopOwnedRecording == nil)
    fx.controller.install()
    #expect(fx.hotkeyService.onStopOwnedRecording != nil)
  }

  /// #5005 §3.9 (Codex whole-diff P2-1): a press waiting for a meeting's engine turn, through the
  /// INSTALLED callbacks with Translate armed at the press. `change` runs while it waits; then the
  /// meeting gives the engine back and the press runs to the end.
  private static func parkedPressAcrossEligibilityChange(
    intent: DictationPolishIntent, useToggle: Bool,
    change: @MainActor (HotkeyController) -> Void,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async -> (
    kernelDriver: KernelDictationDriver, engineLease: EngineLease, turnLog: TurnLogSink
  )? {
    let fx = Self.makeFixture(
      settings: SettingsManager(defaults: TestDefaults.suite("ew-hotkey-\(UUID().uuidString)")!))
    let controller = HotkeyController(
      hotkeyService: fx.hotkeyService, starter: fx.starter, finalizer: fx.finalizer,
      settings: fx.settings, initialRecordTranslatedEligible: true)
    controller.install()
    fx.asr.activeBackendType = .parakeet
    fx.asr.isModelLoaded = true
    guard case .granted(let meeting) = fx.engineLease.admit(.meeting) else {
      Issue.record("the fixture's lease was already held", sourceLocation: sourceLocation)
      return nil
    }
    let toggle = fx.hotkeyService.onToggleRecording
    let start = fx.hotkeyService.onStartRecording
    let press = Task { @MainActor in
      if useToggle { await toggle?(intent) } else { _ = await start?(intent) }
    }
    guard await fx.turnLog.waitFor(containing: "event=waiting", after: 0) else {
      Issue.record("the press never parked", sourceLocation: sourceLocation)
      press.cancel()
      fx.engineLease.release(meeting)
      await press.value
      return nil
    }
    change(controller)
    #expect(fx.engineLease.release(meeting), sourceLocation: sourceLocation)
    await press.value
    return (fx.kernelDriver, fx.engineLease, fx.turnLog)
  }

  /// #5005 §3.9: a Record and translate press that waited while the model switched to one that
  /// cannot translate (or switched away and back) starts nothing in push-to-talk and toggle: no
  /// session, so no take and no translation notice, and the turn goes back unused.
  @Test(arguments: [(false, false), (true, false), (false, true), (true, true)])
  func aWaitingTranslatePressWhoseKeyChangedStartsNothing(
    _ scenario: (useToggle: Bool, backOn: Bool)
  ) async {
    guard
      let result = await Self.parkedPressAcrossEligibilityChange(
        intent: .translate, useToggle: scenario.useToggle,
        change: { controller in
          controller.setRecordTranslatedEligible(false)
          if scenario.backOn { controller.setRecordTranslatedEligible(true) }
        })
    else { return }
    #expect(result.kernelDriver.state == .idle, "a stale Translate press recorded")
    #expect(result.kernelDriver.currentSessionConfig == nil, "a stale Translate press made a take")
    #expect(result.engineLease.isBusy == false, "the stale press kept the engine")
    #expect(result.turnLog.outcomes.count == 1)
  }

  /// #5005 §3.9: with nothing changed while it waits, a Record and translate press still starts
  /// its translated take in push-to-talk and toggle.
  @Test(arguments: [false, true])
  func aWaitingTranslatePressStillEligibleStarts(useToggle: Bool) async {
    guard
      let result = await Self.parkedPressAcrossEligibilityChange(
        intent: .translate, useToggle: useToggle, change: { _ in })
    else { return }
    #expect(result.kernelDriver.state.isActive, "an eligible waited-for Translate press recorded nothing")
    #expect(result.kernelDriver.currentSessionConfig?.polishIntent == .translate)
  }

  /// #5005 §3.9: Translate eligibility changes never touch an ordinary record press or Record
  /// without AI Polish waiting for the meeting: each still starts its own take.
  @Test(arguments: [
    (DictationPolishIntent.configured, false), (.configured, true),
    (.skipPolish, false), (.skipPolish, true),
  ])
  func aWaitingOrdinaryPressIgnoresTranslateEligibility(
    _ scenario: (intent: DictationPolishIntent, useToggle: Bool)
  ) async {
    guard
      let result = await Self.parkedPressAcrossEligibilityChange(
        intent: scenario.intent, useToggle: scenario.useToggle,
        change: { $0.setRecordTranslatedEligible(false) })
    else { return }
    #expect(result.kernelDriver.state.isActive, "an ordinary waited-for press recorded nothing")
    #expect(result.kernelDriver.currentSessionConfig?.polishIntent == scenario.intent)
  }

  /// #5005 §3.9 (Codex whole-diff round 4): in toggle mode a Record and translate press waits for
  /// the meeting, then the model switches to one that cannot translate. The next ordinary Record
  /// toggle is a new request, not "stop that wait": it waits in its place and starts its own
  /// take when the meeting gives the engine back. Control: while Translate is still armed, the
  /// same second toggle still ends the waiting press, as before.
  @Test(arguments: [false, true])
  func anOrdinaryToggleAfterAStaleTranslateWaitStartsItsOwnTake(stale: Bool) async {
    let fx = Self.makeFixture(
      settings: SettingsManager(defaults: TestDefaults.suite("ew-hotkey-\(UUID().uuidString)")!))
    let controller = HotkeyController(
      hotkeyService: fx.hotkeyService, starter: fx.starter, finalizer: fx.finalizer,
      settings: fx.settings, initialRecordTranslatedEligible: true)
    controller.install()
    fx.asr.activeBackendType = .parakeet
    fx.asr.isModelLoaded = true
    guard case .granted(let meeting) = fx.engineLease.admit(.meeting) else {
      Issue.record("the fixture's lease was already held")
      return
    }
    let toggle = fx.hotkeyService.onToggleRecording
    let translatePress = Task { @MainActor in await toggle?(.translate) }
    guard await fx.turnLog.waitFor(containing: "event=waiting", after: 0) else {
      Issue.record("the Translate press never parked")
      fx.engineLease.release(meeting)
      await translatePress.value
      return
    }
    if stale { controller.setRecordTranslatedEligible(false) }
    let ordinaryPress = Task { @MainActor in await toggle?(.configured) }
    if stale {
      guard await fx.turnLog.waitFor(containing: "event=waiting", after: 1) else {
        Issue.record("the ordinary press never queued")
        fx.engineLease.release(meeting)
        await translatePress.value
        await ordinaryPress.value
        return
      }
    }
    await translatePress.value
    #expect(fx.engineLease.release(meeting))
    await ordinaryPress.value
    if stale {
      #expect(fx.kernelDriver.state.isActive, "the ordinary press was swallowed")
      #expect(fx.kernelDriver.currentSessionConfig?.polishIntent == .configured)
    } else {
      #expect(fx.kernelDriver.state == .idle, "a second toggle no longer ends a live wait")
      #expect(fx.engineLease.isBusy == false)
    }
  }

  /// #5005 §3.9 (Codex whole-diff round 5): a Record and translate press waiting for the meeting
  /// ends the moment its key's eligibility changes, so Escape is not left captured for a
  /// recording that can never start. Control: an ordinary waiting press survives the change.
  @Test(arguments: [
    (DictationPolishIntent.translate, false), (.translate, true),
    (.configured, false), (.configured, true),
  ])
  func eligibilityLossEndsOnlyAWaitingTranslatePress(
    _ scenario: (intent: DictationPolishIntent, useToggle: Bool)
  ) async {
    let fx = Self.makeFixture(
      settings: SettingsManager(defaults: TestDefaults.suite("ew-hotkey-\(UUID().uuidString)")!))
    let controller = HotkeyController(
      hotkeyService: fx.hotkeyService, starter: fx.starter, finalizer: fx.finalizer,
      settings: fx.settings, initialRecordTranslatedEligible: true)
    controller.install()
    fx.asr.activeBackendType = .parakeet
    fx.asr.isModelLoaded = true
    guard case .granted(let meeting) = fx.engineLease.admit(.meeting) else {
      Issue.record("the fixture's lease was already held")
      return
    }
    let toggle = fx.hotkeyService.onToggleRecording
    let start = fx.hotkeyService.onStartRecording
    let press = Task { @MainActor in
      if scenario.useToggle { await toggle?(scenario.intent) } else { _ = await start?(scenario.intent) }
    }
    guard await fx.turnLog.waitFor(containing: "event=waiting", after: 0) else {
      Issue.record("the press never parked")
      fx.engineLease.release(meeting)
      await press.value
      return
    }
    #expect(fx.hotkeyService.isCancelArmed)
    controller.setRecordTranslatedEligible(false)
    if scenario.intent == .translate {
      // Ended before the meeting gives anything back. The bounded wait is on the request owner's
      // own outcome line; a wait that survived fails here instead of hanging on the press.
      guard await fx.turnLog.waitFor(containing: "outcome=", after: 0) else {
        Issue.record("the waiting Translate press was not ended when its key changed")
        fx.engineLease.release(meeting)
        await press.value
        return
      }
      await press.value
      #expect(fx.turnLog.outcomes.first?.hasPrefix("cancelled") == true)
      #expect(!fx.hotkeyService.isCancelArmed, "Escape stayed captured for a dead wait")
      #expect(fx.engineLease.release(meeting))
      #expect(fx.kernelDriver.state == .idle)
    } else {
      #expect(fx.turnLog.outcomes.isEmpty, "an ordinary wait was ended")
      #expect(fx.hotkeyService.isCancelArmed)
      #expect(fx.engineLease.release(meeting))
      await press.value
      #expect(fx.kernelDriver.state.isActive)
    }
  }

  /// #5005 §3.9 (Codex whole-diff round 6, phase P2): a Translate press whose key changed before
  /// it reaches the meeting's queue never joins it, so it never arms Escape. Control: the same
  /// press with a current revision joins the queue.
  @Test(arguments: [false, true])
  func aStaleTranslatePressNeverJoinsTheQueue(useToggle: Bool) async {
    let fx = Self.makeFixture(
      settings: SettingsManager(defaults: TestDefaults.suite("ew-hotkey-\(UUID().uuidString)")!))
    let controller = HotkeyController(
      hotkeyService: fx.hotkeyService, starter: fx.starter, finalizer: fx.finalizer,
      settings: fx.settings, initialRecordTranslatedEligible: true)
    controller.install()
    fx.asr.activeBackendType = .parakeet
    fx.asr.isModelLoaded = true
    guard case .granted(let meeting) = fx.engineLease.admit(.meeting) else {
      Issue.record("the fixture's lease was already held")
      return
    }
    // A revision no eligibility change ever produced: the press is stale on arrival.
    let stale = UInt64.max
    let starter = fx.starter
    let press = Task { @MainActor in
      if useToggle {
        await starter.toggle(
          source: .toggleHotkey, polishIntent: .translate, translateEligibilityRevision: stale)
      } else {
        _ = await starter.start(polishIntent: .translate, translateEligibilityRevision: stale)
      }
    }
    // A stale press that joined the queue would wait for the meeting forever; the bounded wait
    // on the owner's own "waiting" line turns that into a failure instead of a hang.
    if await fx.turnLog.waitFor(containing: "event=waiting", after: 0, timeout: .seconds(1)) {
      Issue.record("a stale press joined the queue")
      fx.engineLease.release(meeting)
      await press.value
      return
    }
    await press.value
    #expect(fx.turnLog.count(containing: "event=waiting") == 0, "a stale press joined the queue")
    #expect(!fx.hotkeyService.isCancelArmed, "a stale press armed Escape")
    #expect(fx.kernelDriver.state == .idle)
    #expect(fx.engineLease.release(meeting))
  }

  /// #5005 §3.9 (Codex whole-diff round 6, phase P4): a Translate press admitted after the
  /// meeting and still starting up ends when its key's eligibility changes: Escape disarms at
  /// once, no take is made and the engine goes back. In toggle mode the next ordinary Record
  /// toggle then starts its own take instead of being read as "stop that start".
  @Test(arguments: [false, true])
  func aTranslatePressStartingUpEndsWhenItsKeyChanges(useToggle: Bool) async {
    @MainActor final class Box {
      var controller: HotkeyController?
      var hotkey: HotkeyService?
      var armedAfterChange: Bool?
      var fired = false
    }
    let box = Box()
    let fx = Self.makeFixture(
      settings: SettingsManager(defaults: TestDefaults.suite("ew-hotkey-\(UUID().uuidString)")!),
      duringRecoveryArm: {
        guard !box.fired, let controller = box.controller else { return }
        box.fired = true
        controller.setRecordTranslatedEligible(false)
        box.armedAfterChange = box.hotkey?.isCancelArmed
      })
    let controller = HotkeyController(
      hotkeyService: fx.hotkeyService, starter: fx.starter, finalizer: fx.finalizer,
      settings: fx.settings, initialRecordTranslatedEligible: true)
    box.controller = controller
    box.hotkey = fx.hotkeyService
    controller.install()
    fx.asr.activeBackendType = .parakeet
    fx.asr.isModelLoaded = true
    guard case .granted(let meeting) = fx.engineLease.admit(.meeting) else {
      Issue.record("the fixture's lease was already held")
      return
    }
    let toggle = fx.hotkeyService.onToggleRecording
    let start = fx.hotkeyService.onStartRecording
    let press = Task { @MainActor in
      if useToggle { await toggle?(.translate) } else { _ = await start?(.translate) }
    }
    guard await fx.turnLog.waitFor(containing: "event=waiting", after: 0) else {
      Issue.record("the press never parked")
      fx.engineLease.release(meeting)
      await press.value
      return
    }
    #expect(fx.engineLease.release(meeting))
    await press.value
    #expect(box.fired, "start-up never reached the recovery arm")
    #expect(box.armedAfterChange == false, "Escape stayed armed for a start-up that cannot record")
    #expect(fx.turnLog.count(containing: "event=ended_during_start") == 1)
    #expect(fx.kernelDriver.state == .idle, "a stale Translate start-up recorded")
    #expect(fx.engineLease.isBusy == false)
    if useToggle {
      await toggle?(.configured)
      #expect(fx.kernelDriver.state.isActive, "the next Record toggle was swallowed")
      #expect(fx.kernelDriver.currentSessionConfig?.polishIntent == .configured)
    }
  }

  /// #3973 C1: while a press waits for a meeting's engine turn, the INSTALLED callbacks reach
  /// the one request owner: the cancel shortcut is armed for the wait, and stop, cancel and a
  /// second toggle each end it and disarm cancel again.
  @Test(arguments: ["stop", "cancel", "toggle"])
  func installedCallbacksEndAWaitingPress(route: String) async {
    let fx = Self.makeFixture()
    fx.controller.install()
    guard case .granted(let meeting) = fx.engineLease.admit(.meeting) else {
      Issue.record("the fixture's lease was already held")
      return
    }
    let startPress =
      route == "toggle" ? fx.hotkeyService.onToggleRecording : nil
    let start = fx.hotkeyService.onStartRecording
    let press = Task { @MainActor in
      if let startPress { await startPress(.configured) } else { _ = await start?(.configured) }
    }
    guard await fx.turnLog.waitFor(containing: "event=waiting", after: 0) else {
      Issue.record("the press never parked")
      return
    }
    #expect(fx.hotkeyService.isCancelArmed, "cancel is armed while the press waits")

    switch route {
    case "stop": await fx.hotkeyService.onStopRecording?()
    case "cancel": await fx.hotkeyService.onCancelRecording?()
    default: await fx.hotkeyService.onToggleRecording?(.configured)
    }
    await press.value

    #expect(fx.turnLog.outcomes.count == 1)
    #expect(fx.turnLog.outcomes.first?.hasPrefix("cancelled") == true)
    #expect(!fx.hotkeyService.isCancelArmed, "cancel is disarmed once nothing waits")
    #expect(fx.engineLease.release(meeting))
    #expect(fx.engineLease.isBusy == false, "the ended press took no turn")
  }

  /// #3973 C1: after the wait, while the admitted press is still starting up (parked in its
  /// recovery arm), the cancel shortcut stays armed and the INSTALLED cancel callback ends the
  /// press: no recording, and the engine goes back.
  @Test func theCancelShortcutStaysArmedThroughStartUpAfterTheWait() async {
    @MainActor final class Box { var hotkey: HotkeyService? }
    let box = Box()
    var armedDuringStartUp: Bool?
    let fx = Self.makeFixture(
      settings: SettingsManager(defaults: TestDefaults.suite("ew-hotkey-\(UUID().uuidString)")!),
      duringRecoveryArm: {
      guard let hotkey = box.hotkey else { return }
      armedDuringStartUp = hotkey.isCancelArmed
      await hotkey.onCancelRecording?()
    })
    box.hotkey = fx.hotkeyService
    fx.controller.install()
    fx.asr.activeBackendType = .parakeet
    fx.asr.isModelLoaded = true
    guard case .granted(let meeting) = fx.engineLease.admit(.meeting) else {
      Issue.record("the fixture's lease was already held")
      return
    }
    let start = fx.hotkeyService.onStartRecording
    let press = Task { @MainActor in _ = await start?(.configured) }
    guard await fx.turnLog.waitFor(containing: "event=waiting", after: 0) else {
      Issue.record("the press never parked")
      return
    }
    #expect(fx.engineLease.release(meeting))
    await press.value

    #expect(armedDuringStartUp == true, "cancel was off while the admitted press started up")
    #expect(fx.turnLog.count(containing: "event=ended_during_start") == 1)
    #expect(fx.kernelDriver.state == .idle, "a cancelled press recorded")
    #expect(fx.engineLease.isBusy == false)
    #expect(!fx.hotkeyService.isCancelArmed, "cancel is disarmed once nothing waits or starts")
  }

  @Test func installPushesInitialRecordingModeAndKeyConfiguration() {
    let fx = Self.makeFixture()
    fx.settings.recordingMode = .pushToTalk
    fx.settings.cancelKeyCode = 53
    fx.settings.toggleKeyCode = 100
    fx.controller.install()
    #expect(fx.hotkeyService.recordingMode == .pushToTalk)
    #expect(fx.hotkeyService.cancelKeyCode == 53)
    #expect(fx.hotkeyService.toggleKeyCode == 100)
  }

  /// #3106: the two new shortcuts are hydrated from settings at install, not left on the service's
  /// shipped fallback until the user happens to edit them.
  @Test func installPushesTheLastDictationBindings() {
    // An isolated store: these four keys must not leak into the shared defaults other suites read.
    let name = "ew.hotkeyControllerInstall." + UUID().uuidString
    let suite = TestDefaults.suite(name)!
    suite.removePersistentDomain(forName: name)
    defer { suite.removePersistentDomain(forName: name) }
    let fx = Self.makeFixture(settings: SettingsManager(defaults: suite))
    fx.settings.pasteLastKeyCode = 2
    fx.settings.pasteLastModifiers = [.command, .shift]
    fx.settings.copyLastKeyCode = 3
    fx.settings.copyLastModifiers = [.option, .shift]
    fx.controller.install()
    #expect(
      fx.hotkeyService.binding(for: .pasteLast)
        == .keyboard(keyCode: 2, modifiers: [.command, .shift]))
    #expect(
      fx.hotkeyService.binding(for: .copyLast)
        == .keyboard(keyCode: 3, modifiers: [.option, .shift]))
  }

  /// #5005: install hands the service the saved Translate binding AND its eligibility, so a greyed
  /// key is never armed for a moment at launch; a later eligibility change reaches the service.
  @Test func installPushesTheTranslateBindingAndEligibility() {
    let name = "ew.hotkeyControllerInstall." + UUID().uuidString
    let suite = TestDefaults.suite(name)!
    suite.removePersistentDomain(forName: name)
    defer { suite.removePersistentDomain(forName: name) }
    let fx = Self.makeFixture(settings: SettingsManager(defaults: suite))
    let chord = ShortcutBinding.keyboard(keyCode: 98, modifiers: [.control, .shift])
    fx.settings.recordTranslatedBinding = chord

    fx.controller.install()
    #expect(fx.hotkeyService.recordTranslatedBinding == chord)
    #expect(fx.hotkeyService.recordTranslatedEligible == false)

    let eligible = HotkeyController(
      hotkeyService: fx.hotkeyService, starter: fx.starter, finalizer: fx.finalizer,
      settings: fx.settings, initialRecordTranslatedEligible: true)
    eligible.install()
    #expect(fx.hotkeyService.recordTranslatedEligible == true)
    eligible.setRecordTranslatedEligible(false)
    #expect(fx.hotkeyService.recordTranslatedEligible == false)
    #expect(fx.hotkeyService.recordTranslatedBinding == chord, "eligibility never edits the binding")
  }

  @Test func onIsProcessingDelegatesToStarter() {
    let fx = Self.makeFixture()
    fx.controller.install()
    // Pipelines are .idle → starter.isProcessing == false.
    #expect(fx.hotkeyService.onIsProcessing?() == false)
  }

  @Test func liveSettingsUpdatesFlowThroughSharedHotkeyServiceInstance() {
    // Shared-instance premise: HotkeyController wires the same HotkeyService
    // instance that PipelineSettingsSync mutates. A live settings change
    // routed through PSS must show up on the service HotkeyController wired.
    let fx = Self.makeFixture()
    fx.controller.install()
    let originalMode = fx.hotkeyService.recordingMode
    let newMode: RecordingMode = originalMode == .pushToTalk ? .toggle : .pushToTalk
    fx.settings.recordingMode = newMode
    fx.settingsSync.handleSettingChanged(.recordingMode, settings: fx.settings)
    #expect(fx.hotkeyService.recordingMode == newMode)
  }

  /// #5060: `install()` hydrates `stickyKeysModifierTap` from settings and `PipelineSettingsSync`
  /// forwards live flips to the shared `HotkeyService`.
  @Test func installAndLiveSyncForwardStickyKeysModifierTap() {
    let name = "ew.hotkeyControllerInstall.sticky." + UUID().uuidString
    let suite = TestDefaults.suite(name)!
    suite.removePersistentDomain(forName: name)
    defer { suite.removePersistentDomain(forName: name) }
    let fx = Self.makeFixture(settings: SettingsManager(defaults: suite))
    fx.settings.stickyKeysModifierTap = true
    fx.controller.install()
    #expect(fx.hotkeyService.stickyKeysModifierTap == true)

    fx.settings.stickyKeysModifierTap = false
    fx.settingsSync.handleSettingChanged(.stickyKeysModifierTap, settings: fx.settings)
    #expect(fx.hotkeyService.stickyKeysModifierTap == false)
  }

  /// #5060: a second Sticky Keys tap arriving while the first tap's start is held in
  /// `isSelectedModelInstalled` or recovery arm cancels that start cleanly and keeps phase parity
  /// so the third tap starts a fresh recording.
  @Test(arguments: [false, true])
  func secondStickyKeysTapDuringStartCancelsAndPreservesThirdTapParity(holdArm: Bool) async throws {
    let name = "ew.hotkeyControllerInstall.stickyCancel." + UUID().uuidString
    let suite = TestDefaults.suite(name)!
    defer { suite.removePersistentDomain(forName: name) }
    let effects = RecordingDesktopHotkeyEffects()
    let leftOpt = ModifierKeyCodes.leftOption
    let rightOpt = ModifierKeyCodes.rightOption
    effects.keyStates.withLock { $0 = [leftOpt: .up, rightOpt: .up] }
    let (entered, release) = (AudioUnitLaneTests.Signal(), AudioUnitLaneTests.Signal())
    let tap2Settled = AudioUnitLaneTests.Signal()
    let tap1Settled = AudioUnitLaneTests.Signal()
    let tap3Settled = AudioUnitLaneTests.Signal()
    var blockCheck = true
    let fx = Self.makeFixture(
      settings: SettingsManager(defaults: suite),
      effects: effects,
      stickyKeysReader: { true },
      duringRecoveryArm: {
        guard holdArm, blockCheck else { return }
        entered.fire()
        _ = await release.wait()
      })
    fx.asr.activeBackendType = .parakeet
    fx.asr.isModelLoaded = true
    fx.settings.recordingMode = .toggle
    fx.settings.stickyKeysModifierTap = true
    fx.starter.isSelectedModelInstalled = {
      guard !holdArm, blockCheck else { return true }
      entered.fire()
      _ = await release.wait()
      return true
    }
    var settledCount = 0
    fx.hotkeyService.onQueuedToggleSettledForTesting = {
      settledCount += 1
      switch settledCount {
      case 1: tap2Settled.fire()
      case 2: tap1Settled.fire()
      default: tap3Settled.fire()
      }
    }
    fx.controller.install()
    fx.controller.startIfEnabled()
    defer { fx.hotkeyService.stop() }
    let sink = try #require(effects.keyboardListenerDispositionSink)
    // macOS Sticky Keys transitions as recorded on macOS 27.3 (`NX_SUBTYPE_STICKYKEYS_ALTERNATE_*`).
    func transition(_ subtype: Int, at t: TimeInterval) -> KeyboardEventDisposition {
      sink(
        KeyEventValue(
          kind: .stickyKeysTransition, keyCode: 0, rawFlags: 0, timestamp: t,
          stickyKeysSubtype: subtype))
    }

    // Tap 1 (latch) enters startup and claims the engine lease while suspended.
    #expect(transition(112, at: 1) == .pass)
    #expect(
      sink(KeyEventValue(kind: .flagsChanged, keyCode: leftOpt, rawFlags: 0x80120, timestamp: 1))
        == .consume)
    #expect(await entered.wait())
    #expect(fx.engineLease.currentHolder == .dictation)

    // Tap 2 (lock) cancels Tap 1 immediately and frees the lease; releasing the check mints nothing.
    #expect(transition(122, at: 2) == .pass)
    #expect(await tap2Settled.wait())
    #expect(fx.engineLease.isBusy == false)
    blockCheck = false
    release.fire()
    #expect(await tap1Settled.wait())
    #expect(fx.kernelDriver.state == .idle)

    // Tap 3 (unlock) starts a fresh recording cleanly.
    #expect(transition(132, at: 3) == .pass)
    #expect(
      sink(KeyEventValue(kind: .flagsChanged, keyCode: leftOpt, rawFlags: 0x100, timestamp: 3))
        == .consume)
    #expect(await tap3Settled.wait())
    #expect(fx.kernelDriver.state.isActive)
  }

  @Test func startIfEnabledHonorsSettingsHotkeyFlag() {
    let fx = Self.makeFixture()
    // #881 TO-3: assert the gate is actually honored via the observable
    // `isEnabled` flag (set synchronously by HotkeyService.start()), not just
    // that the call doesn't crash. The prior test had zero #expect, so it
    // stayed green under gate-inverted, gate-removed, and gate-never-starts
    // regressions.
    fx.settings.hotkeyEnabled = false
    fx.controller.startIfEnabled()  // gate closed → start() must NOT run
    #expect(fx.hotkeyService.isEnabled == false)
    fx.settings.hotkeyEnabled = true
    fx.controller.startIfEnabled()  // gate open → start() runs
    #expect(fx.hotkeyService.isEnabled == true)
    fx.hotkeyService.stop()
  }

  @Test func suspendAndResumeAreIdempotentAndObservable() {
    // #1592: the prior version of this test called suspend()/resume() with
    // zero #expect calls, and after only install() (never startIfEnabled()),
    // isEnabled stayed false — HotkeyService.suspend()/resume() both guard on
    // isEnabled, so every call silently no-op'd. It passed regardless of
    // whether suspend/resume worked, were inverted, or were deleted.
    let fx = Self.makeFixture()
    fx.settings.hotkeyEnabled = true
    fx.controller.startIfEnabled()
    #expect(fx.hotkeyService.isEnabled == true)
    #expect(fx.hotkeyService.isSuspended == false)

    fx.controller.suspend()
    #expect(fx.hotkeyService.isSuspended == true)
    fx.controller.suspend()  // idempotent: already suspended, must stay suspended
    #expect(fx.hotkeyService.isSuspended == true)

    fx.controller.resume()
    #expect(fx.hotkeyService.isSuspended == false)
    fx.controller.resume()  // idempotent: already resumed, must stay resumed
    #expect(fx.hotkeyService.isSuspended == false)

    fx.hotkeyService.stop()
  }

  // MARK: - #1631 publication contract

  /// The identity comparison is the whole design: publication happens only when
  /// the session the press started is still the running one. It lives in the
  /// REAL installed closure, so it is driven here rather than through an injected
  /// double — an injected closure would prove only that the test can return a
  /// value it chose itself.
  @Test("the installed publication callback publishes only for the running session")
  func publicationRequiresTheStartedSession() throws {
    let fx = Self.makeFixture()
    fx.controller.install()
    let request = try #require(fx.hotkeyService.onLockRequested)

    // Both drivers are idle in this fixture, so no session is continuing and any
    // id must be refused. This is the negative side of the two-way control.
    #expect(fx.starter.activeDriver.continuingSessionID == nil)
    if case .notLockable = request("some-session-that-is-not-running") {
      // Expected.
    } else {
      Issue.record("expected .notLockable when no session is continuing")
    }
    #expect(
      fx.finalizer.recordingLockedAccess.get() == false,
      "a refused publication must not have written the shared lock")
  }

  #if DEBUG

    /// Positive control: with a session genuinely continuing, the SAME closure
    /// publishes. Without this the negative test above would also pass for a
    /// callback that refuses unconditionally, which would silently disable
    /// hands-free for everyone.
    ///
    /// The WHOLE test is `#if DEBUG`, not just its body: a Release build would
    /// otherwise still register it and pass it having asserted nothing, which is
    /// a green that means less than no test at all.
    @Test("the installed publication callback publishes for the continuing session")
    func publicationSucceedsForTheRunningSession() throws {
      let fx = Self.makeFixture()
      fx.controller.install()
      let request = try #require(fx.hotkeyService.onLockRequested)

      fx.starter.activeDriver.kernelForTesting.testForceState(.live)
      let running = try #require(
        fx.starter.activeDriver.continuingSessionID,
        "precondition: a live session must report a continuing id")

      if case .published = request(running) {
        #expect(
          fx.finalizer.recordingLockedAccess.get(),
          "a published lock must have written the shared lock")
      } else {
        Issue.record("expected .published for the continuing session")
      }

      // And the same closure still refuses a DIFFERENT id while that session runs.
      if case .notLockable = request("a-different-session") {
        // Expected.
      } else {
        Issue.record("expected .notLockable for a different session")
      }
    }

  #endif

}
