import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit

#if DEBUG

  /// Telemetry Bible Phase 4 (#1173): coalescing, source classification,
  /// projection, and the onboarding-completion baseline of `SettingsChangeTelemetry`.
  /// The debounce delay is bypassed by calling `flush()` directly — it is not a
  /// SUT measurement, so no clock seam is needed (`tests-no-real-time-scheduling-precision`).
  /// Body is synchronous (set hook → mutate → flush → read → restore), so the
  /// process-global `testEventHook` is flake-immune (suite is `.serialized`).
  @MainActor
  @Suite("Settings change telemetry", .serialized, .tags(.observabilityContract))
  struct SettingsChangeTelemetryTests {

    /// Collects every `settings.changed` event the hook sees, in order.
    final class DeltaBox: @unchecked Sendable {
      private let lock = NSLock()
      private var stored: [CapturedTelemetryEvent] = []
      func add(_ e: CapturedTelemetryEvent) { lock.withLock { stored.append(e) } }
      func clear() { lock.withLock { stored.removeAll() } }
      var all: [CapturedTelemetryEvent] { lock.withLock { stored } }
    }

    final class BaselineSpy: @unchecked Sendable {
      private let lock = NSLock()
      private var n = 0
      func bump() { lock.withLock { n += 1 } }
      var count: Int { lock.withLock { n } }
    }

    /// Build a settings manager + wired observer + a captured-delta box.
    /// `onboarding` defaults to `.completed` so changes are NOT suppressed.
    private func makeHarness(
      onboarding: OnboardingState = .completed
    ) -> (SettingsManager, SettingsChangeTelemetry, DeltaBox, BaselineSpy) {
      let suite = TestDefaults.suite("SCT-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      settings.onboardingState = onboarding
      let spy = BaselineSpy()
      let telemetry = SettingsChangeTelemetry(
        settings: settings, cloudModelList: { CloudModelListSeed.current },
        emitBaseline: { spy.bump() })
      settings.onChange = { [weak telemetry] key in telemetry?.handle(key) }
      let box = DeltaBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "settings.changed" { box.add(event) }
      }
      return (settings, telemetry, box, spy)
    }

    private func deltas(_ box: DeltaBox, setting: String) -> [CapturedTelemetryEvent] {
      box.all.filter { $0.stringProps["setting"] == setting }
    }

    @Test("Fast Bluetooth Mode reports on or off, never which headset")
    func fastBluetoothReportsNoHeadset() throws {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      var expected = SettingsProjection.snapshotConfig(settings, list: nil)
      #expect(expected["fast_bluetooth"] == "off")
      settings.setFastBluetooth(true, for: "uid", name: "Headset")
      telemetry.flush()
      expected["fast_bluetooth"] = "on"
      #expect(SettingsProjection.snapshotConfig(settings, list: nil) == expected)
      let delta = try #require(deltas(box, setting: "fast_bluetooth").first)
      #expect(box.all.count == 1)
      #expect(delta.stringProps.values.allSatisfy { !$0.contains("uid") && $0 != "Headset" })
    }

    // MARK: - #4353 D6: model recognition from the cloud model list

    @MainActor final class ListBox { var list: CloudModelList? }

    static func telemetryList(_ ids: [(String, String, Bool)]) -> CloudModelList? {
      let rows = ids.map { provider, id, hidden in
        let request =
          provider == "openAI"
          ? #"{"openAIEffort":"omit","temperature":"include"}"#
          : provider == "gemini"
            ? #"{"geminiThinking":"none"}"# : #"{"claudeShape":"thinkingDisabled"}"#
        let chat = provider == "openAI" ? "true" : "false"
        return
          #"{"provider":"\#(provider)","id":"\#(id)","recommended":false,"hidden":\#(hidden),"request":\#(request),"supportsChatCompletions":\#(chat),"allowsFileBatch":true}"#
      }.joined(separator: ",")
      return try? CloudModelList.validated(
        from: Data(#"{"schema":2,"updated":"2026-11-04","models":[\#(rows)]}"#.utf8)
      ).get()
    }

    @Test("cloud ids project per provider, case-sensitively, with hidden and dated rows recognised")
    func cloudModelProjectionFromList() throws {
      let list = Self.telemetryList([
        ("openAI", "gpt-listed", false), ("openAI", "gpt-secret-row", true),
        ("claude", "claude-new", false), ("claude", "claude-new-20260101", false),
      ])
      func model(_ provider: LLMProvider, _ id: String) -> String {
        SettingsProjection.model(provider: provider, id: id, list: list)
      }
      #expect(model(.openAI, "gpt-listed") == "gpt-listed")
      #expect(model(.openAI, "GPT-LISTED") == "custom", "case-sensitive")
      #expect(model(.claude, "gpt-listed") == "custom", "another provider's row never applies")
      #expect(model(.openAI, "gpt-secret-row") == "gpt-secret-row", "hidden rows stay recognised")
      #expect(model(.openAI, "gpt-listed-2026-04-23") == "gpt-listed", "dated id inherits its base")
      #expect(model(.claude, "claude-new-20260101") == "claude-new-20260101", "an exact dated row")
      #expect(model(.claude, "claude-new-20260202") == "claude-new")
      #expect(model(.openAI, "gpt-my-private-tune") == "custom")
      #expect(model(.openAI, "") == "none")
      #expect(SettingsProjection.model(provider: .openAI, id: "gpt-listed", list: nil) == "custom")

      let settings = SettingsManager(defaults: TestDefaults.suite("SCT-4353-\(UUID().uuidString)")!)
      settings.llmProvider = .openAI
      settings.llmModel = "gpt-listed"
      #expect(
        SettingsProjection.value(for: .fileImportLLMModel, settings: settings, list: list)
          == "follows_dictation")
      #expect(
        SettingsProjection.value(for: .llmModel, settings: settings, list: list) == "gpt-listed")
      #expect(
        SettingsProjection.snapshotConfig(settings, list: list)["llm_model"]
          == SettingsProjection.value(for: .llmModel, settings: settings, list: list),
        "standing snapshot and change events share one projection")
    }

    @Test("a list refresh is not a model change; a real change near a refresh is still reported")
    func listRefreshIsNotAModelChange() throws {
      let suite = TestDefaults.suite("SCT-4353-refresh-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      settings.onboardingState = .completed
      settings.llmProvider = .openAI
      settings.llmModel = "gpt-new"
      let lists = ListBox()
      lists.list = Self.telemetryList([("openAI", "gpt-old", false)])
      let telemetry = SettingsChangeTelemetry(
        settings: settings, cloudModelList: { lists.list }, emitBaseline: {})
      settings.onChange = { [weak telemetry] key in telemetry?.handle(key) }
      let box = DeltaBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "settings.changed" { box.add(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      // The list now recognises `gpt-new` (it read `custom` before). The user then writes the
      // same model again and switches provider and back: nothing about the model changed.
      lists.list = Self.telemetryList([("openAI", "gpt-old", false), ("openAI", "gpt-new", false)])
      settings.llmModel = "gpt-new"
      settings.llmProvider = .gemini
      settings.llmProvider = .openAI
      settings.llmModel = "gpt-new"
      telemetry.flush()
      #expect(deltas(box, setting: "llm_model").isEmpty, "no fabricated delta: \(box.all)")

      // A real change right after another refresh is reported, under the current list.
      lists.list = Self.telemetryList([("openAI", "gpt-new", false), ("openAI", "gpt-old", false)])
      settings.llmModel = "gpt-old"
      telemetry.flush()
      let changed = deltas(box, setting: "llm_model")
      #expect(changed.count == 1)
      #expect(changed.first?.stringProps["from"] == "gpt-new")
      #expect(changed.first?.stringProps["to"] == "gpt-old")
    }

    @Test("Smart insertion emits one privacy-safe on-to-off delta")
    func smartInsertionDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.smartInsertion = false
      telemetry.flush()

      let d = deltas(box, setting: "smart_insertion")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "on")
      #expect(d.first?.stringProps["to"] == "off")
      #expect(d.first?.stringProps["source"] == "user")
      #expect(
        SettingsProjection.value(
          for: .smartInsertion, settings: settings, list: CloudModelListSeed.current) == "off")
    }

    @Test("#4841: the silent-mic warning switch emits one privacy-safe on-to-off delta")
    func silentMicWarningsDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.silentMicWarnings = false
      telemetry.flush()

      let d = deltas(box, setting: "silent_mic_warnings")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "on", "ships on — that is the baseline")
      #expect(d.first?.stringProps["to"] == "off")
      #expect(d.first?.stringProps["source"] == "user")
      #expect(
        SettingsProjection.value(
          for: .silentMicWarnings, settings: settings, list: CloudModelListSeed.current) == "off")
    }

    /// #3269: the privacy switches are never reported, so turning metrics off sends no final
    /// "opted out" row (founder 2026-09-28). Smart insertion in the same flush is the positive
    /// control: it proves the harness captured deltas, so an empty privacy result is not a
    /// dead hook.
    @Test("Privacy switches emit no settings delta while a tracked setting still does")
    func privacySwitchesEmitNoDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.shareUsageMetrics = false
      settings.sendCrashReports = false
      settings.smartInsertion = false
      telemetry.flush()

      #expect(SettingsProjection.logicals(for: .shareUsageMetrics) == [])
      #expect(SettingsProjection.logicals(for: .sendCrashReports) == [])
      #expect(box.all.map { $0.stringProps["setting"] } == ["smart_insertion"])
    }

    /// #4287: the summary engine reports its provider kind only; summary model edits send
    /// nothing. Smart insertion in the same flush is the positive control.
    @Test("the summary engine emits a provider delta and no model delta")
    func summaryEngineEmitsProviderOnly() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      // Before migration (a store that never finished onboarding) the choice is absent.
      let unmigrated = SettingsManager(
        defaults: TestDefaults.suite("ew.tests.4287.telemetry.\(UUID().uuidString)")!)
      #expect(
        SettingsProjection.value(
          for: .meetingSummaryLLMProvider, settings: unmigrated, list: CloudModelListSeed.current)
          == "unset")

      settings.meetingSummaryLLMProvider = .claude
      settings.meetingSummaryLLMModel = "claude-private-name"
      settings.meetingSummaryOllamaModel = "my-local-model"
      settings.smartInsertion = false
      telemetry.flush()

      #expect(SettingsProjection.logicals(for: .meetingSummaryLLMModel) == [])
      #expect(SettingsProjection.logicals(for: .meetingSummaryOllamaModel) == [])
      #expect(
        SettingsProjection.value(
          for: .meetingSummaryLLMProvider, settings: settings, list: CloudModelListSeed.current)
          == "claude")
      let summary = deltas(box, setting: "meeting_summary_llm_provider")
      #expect(summary.count == 1)
      #expect(summary.first?.stringProps["to"] == "claude")
      #expect(
        Set(box.all.compactMap { $0.stringProps["setting"] })
          == ["meeting_summary_llm_provider", "smart_insertion"])
    }

    /// #2087. Off-to-on is the direction that matters: the feature ships OFF, so
    /// every real adoption event is this transition, and adoption is the single
    /// question that decides whether the rest of Escape Recovery earns its keep.
    ///
    /// Asserts the logical name and both endpoints, not just that something was
    /// emitted. Without the endpoints, a projection wired to the wrong setting
    /// would still emit one `escape_recovery` delta and pass.
    @Test("Escape Recovery emits one privacy-safe on-to-off delta")
    func escapeRecoveryDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.escapeRecoveryEnabled = false
      telemetry.flush()

      let d = deltas(box, setting: "escape_recovery")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "on", "ships on — that is the baseline")
      #expect(d.first?.stringProps["to"] == "off")
      #expect(d.first?.stringProps["source"] == "user")
      #expect(
        SettingsProjection.value(
          for: .escapeRecovery, settings: settings, list: CloudModelListSeed.current) == "off")
    }

    /// The projection must follow the SETTING, not a constant. A value hard-wired
    /// to "on" would satisfy the delta test above on its `to` assertion alone.
    @Test("the Escape Recovery projection tracks the setting in both directions")
    func escapeRecoveryProjectionTracksBothDirections() {
      let (settings, _, _, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      #expect(
        SettingsProjection.value(
          for: .escapeRecovery, settings: settings, list: CloudModelListSeed.current) == "on")
      settings.escapeRecoveryEnabled = false
      #expect(
        SettingsProjection.value(
          for: .escapeRecovery, settings: settings, list: CloudModelListSeed.current) == "off")
      settings.escapeRecoveryEnabled = true
      #expect(
        SettingsProjection.value(
          for: .escapeRecovery, settings: settings, list: CloudModelListSeed.current) == "on")
    }

    // MARK: - #2450 spoken punctuation start word

    /// Both logicals ride the one `SettingKey`, and each coalesces and suppresses its own net no-ops.
    /// The positive controls are what make the negative assertions mean something: each test also
    /// shows the OTHER logical's delta is the one that did fire.
    @Test("All three spoken-punctuation logicals route from the one setting key")
    func spokenPunctuationRoutesBothLogicals() {
      #expect(
        SettingsProjection.logicals(for: .spokenPunctuation) == [
          .spokenPunctuation, .spokenPunctuationStartWord, .spokenPunctuationPeriodWord,
        ])
    }

    @Test("Turning the switch on reports the switch and never a customisation")
    func spokenPunctuationSwitchAlone() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.spokenPunctuation.enabled = true
      telemetry.flush()

      let switchDeltas = deltas(box, setting: "spoken_punctuation")
      #expect(switchDeltas.count == 1)
      #expect(switchDeltas.first?.stringProps["from"] == "off")
      #expect(switchDeltas.first?.stringProps["to"] == "on")
      #expect(deltas(box, setting: "spoken_punctuation_start_word").isEmpty)
      #expect(deltas(box, setting: "spoken_punctuation_period_word").isEmpty)
    }

    /// #4216. The switch ships on, so every real signal is on to off. The main switch and the start
    /// word are the negative siblings; a bounce back to on before the flush is a net no-op.
    @Test("Turning the English period switch off reports on to off and nothing else")
    func spokenPunctuationPeriodWordDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.spokenPunctuation.englishPeriodWord = false
      telemetry.flush()

      let periodDeltas = deltas(box, setting: "spoken_punctuation_period_word")
      #expect(periodDeltas.count == 1)
      #expect(periodDeltas.first?.stringProps["from"] == "on")
      #expect(periodDeltas.first?.stringProps["to"] == "off")
      #expect(periodDeltas.first?.stringProps["source"] == "user")
      #expect(deltas(box, setting: "spoken_punctuation").isEmpty)
      #expect(deltas(box, setting: "spoken_punctuation_start_word").isEmpty)

      box.clear()
      settings.spokenPunctuation.englishPeriodWord = true
      settings.spokenPunctuation.englishPeriodWord = false
      telemetry.flush()
      #expect(
        deltas(box, setting: "spoken_punctuation_period_word").isEmpty,
        "off to on to off inside one window is a net no-op")
    }

    /// #4216. `settings.snapshot` is what counts the users who never touch the switch, so a fresh
    /// install must report `on` through the real builder and capture hook, with no seeding.
    @Test(
      "A fresh install's settings.snapshot reports the period switch on, then off after a change")
    func spokenPunctuationPeriodWordSnapshot() {
      let suite = TestDefaults.suite("SCT-Snap-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      let keychain = KeychainManager()
      let builder = StandingSnapshotBuilder(
        settings: settings,
        keychainManager: keychain,
        customWordsCoordinator: CustomWordsCoordinator(),
        permissions: PermissionsService(
          accessibilityReader: { true },
          initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true),
          flagStore: TestDefaults.permissionFlags()),
        cloudModelList: { CloudModelListSeed.current },
        snippetsCount: { 0 }, snippetsKeywordIsDefault: { true }, afterSnippetStartup: { $0() },
        readHasApiKeys: { done in
          done(
            (try? keychain.retrieve(key: KeychainManager.openAIKeyID)) != nil
              || (try? keychain.retrieve(key: KeychainManager.geminiKeyID)) != nil
              || (try? keychain.retrieve(key: KeychainManager.claudeKeyID)) != nil)
        })
      let box = DeltaBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "settings.snapshot" { box.add(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      builder.emit()
      let fresh = box.all
      #expect(fresh.count == 1)
      #expect(fresh.first?.stringProps["spoken_punctuation_period_word"] == "on")
      #expect(fresh.first?.stringProps["spoken_punctuation"] == "off")
      #expect(fresh.first?.stringProps["spoken_punctuation_start_word"] == "default")

      box.clear()
      settings.spokenPunctuation.englishPeriodWord = false
      builder.emit()
      #expect(box.all.first?.stringProps["spoken_punctuation_period_word"] == "off")
      #expect(box.all.first?.stringProps["spoken_punctuation"] == "off")
    }

    @Test("Customising a start word reports default to customised, never the switch or the word")
    func spokenPunctuationStartWordDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.commitSpokenPunctuationStartWord("Sprich", language: "de")
      telemetry.flush()

      let wordDeltas = deltas(box, setting: "spoken_punctuation_start_word")
      #expect(wordDeltas.count == 1)
      #expect(wordDeltas.first?.stringProps["from"] == "default")
      #expect(wordDeltas.first?.stringProps["to"] == "customised")
      #expect(wordDeltas.first?.stringProps["source"] == "user")
      #expect(deltas(box, setting: "spoken_punctuation").isEmpty)

      // The typed word must appear in NO property of any bucket.
      for event in box.all {
        let values = Array(event.stringProps.values) + Array(event.stringProps.keys)
        #expect(values.allSatisfy { !$0.contains("Sprich") }, "event: \(event.name)")
      }
    }

    @Test("A to B on a start word is a net no-op, and a reset reports customised to default")
    func spokenPunctuationStartWordCoarseDeltas() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.commitSpokenPunctuationStartWord("Sprich", language: "de")
      telemetry.flush()
      box.clear()

      settings.commitSpokenPunctuationStartWord("Schreibe", language: "de")
      telemetry.flush()
      #expect(
        deltas(box, setting: "spoken_punctuation_start_word").isEmpty,
        "customised to customised is the same coarse shape")

      settings.resetSpokenPunctuationStartWord(language: "de")
      telemetry.flush()
      let reset = deltas(box, setting: "spoken_punctuation_start_word")
      #expect(reset.count == 1)
      #expect(reset.first?.stringProps["from"] == "customised")
      #expect(reset.first?.stringProps["to"] == "default")
    }

    @Test("The settings baseline carries all three logicals and tracks them")
    func spokenPunctuationBaseline() {
      let (settings, _, _, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      let atDefault = SettingsProjection.snapshotConfig(settings, list: CloudModelListSeed.current)
      #expect(atDefault["spoken_punctuation"] == "off")
      #expect(atDefault["spoken_punctuation_start_word"] == "default")
      #expect(atDefault["spoken_punctuation_period_word"] == "on")

      settings.spokenPunctuation.enabled = true
      settings.commitSpokenPunctuationStartWord("Sprich", language: "de")
      let changed = SettingsProjection.snapshotConfig(settings, list: CloudModelListSeed.current)
      #expect(changed["spoken_punctuation"] == "on")
      #expect(changed["spoken_punctuation_start_word"] == "customised")
      #expect(changed["spoken_punctuation_period_word"] == "on", "the start word left it alone")
      #expect(changed.values.allSatisfy { !$0.contains("Sprich") })
    }

    // MARK: - #1987 toggle hotkey identity fan-out

    @Test("Binding the Globe key emits an identity delta while shape stays a no-op")
    func globeBindEmitsShapeAndIdentity() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.toggleKeyCode = ModifierKeyCodes.globe
      telemetry.flush()

      let identity = deltas(box, setting: "toggle_hotkey_identity")
      #expect(identity.count == 1)
      #expect(identity.first?.stringProps["from"] == "right_option")
      #expect(identity.first?.stringProps["to"] == "globe")
      // Shape is unchanged: both keys are modifier-only. That is precisely why
      // identity had to exist, so assert the shape delta is SUPPRESSED as a no-op
      // rather than merely absent by accident.
      #expect(deltas(box, setting: "toggle_hotkey_shape").isEmpty)
    }

    /// The two logicals must coalesce and suppress independently. A chord bind
    /// changes both, so both must emit.
    @Test("Binding a chord key emits both shape and identity deltas")
    func chordBindEmitsBoth() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.toggleKeyCode = 0  // 'A', a chord key
      telemetry.flush()

      let shape = deltas(box, setting: "toggle_hotkey_shape")
      let identity = deltas(box, setting: "toggle_hotkey_identity")
      #expect(shape.count == 1)
      #expect(shape.first?.stringProps["to"] == "chord")
      #expect(identity.count == 1)
      #expect(identity.first?.stringProps["to"] == "chord")
    }

    @Test("A→B→A on the toggle key is a net no-op for both logicals")
    func toggleKeyNetNoOpSuppressesBoth() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.toggleKeyCode = ModifierKeyCodes.globe
      settings.toggleKeyCode = ModifierKeyCodes.rightOption  // back to the default
      telemetry.flush()

      #expect(deltas(box, setting: "toggle_hotkey_identity").isEmpty)
      #expect(deltas(box, setting: "toggle_hotkey_shape").isEmpty)
    }

    /// Guards the "shape-only" instruction: push-to-talk and cancel must NOT gain
    /// identity telemetry, so a fan-out written for the toggle key cannot leak.
    @Test("Push-to-talk and cancel hotkeys remain shape-only")
    func otherHotkeyRolesStayShapeOnly() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      settings.pushToTalkKeyCode = ModifierKeyCodes.globe
      settings.cancelKeyCode = 0
      telemetry.flush()

      #expect(box.all.allSatisfy { $0.stringProps["setting"] != "push_to_talk_hotkey_identity" })
      #expect(box.all.allSatisfy { $0.stringProps["setting"] != "cancel_hotkey_identity" })
      #expect(deltas(box, setting: "toggle_hotkey_identity").isEmpty)
    }

    /// The routing contract itself, asserted exactly. The grouped delta tests
    /// below pass even if `.toggleModifiers` silently loses identity, because a
    /// key-code write in the same window already enqueued it.
    @Test("Both toggle raw keys route to exactly shape and identity")
    func toggleKeysRouteToBothLogicals() {
      #expect(
        SettingsProjection.logicals(for: .toggleKeyCode)
          == [.toggleHotkeyShape, .toggleHotkeyIdentity])
      #expect(
        SettingsProjection.logicals(for: .toggleModifiers)
          == [.toggleHotkeyShape, .toggleHotkeyIdentity])
    }

    @Test("Other hotkey roles route to shape only, and uninstrumented keys to nothing")
    func otherKeysRoutingUnchanged() {
      #expect(SettingsProjection.logicals(for: .pushToTalkKeyCode) == [.pushToTalkHotkeyShape])
      #expect(SettingsProjection.logicals(for: .pushToTalkModifiers) == [.pushToTalkHotkeyShape])
      #expect(SettingsProjection.logicals(for: .cancelKeyCode) == [.cancelHotkeyShape])
      #expect(SettingsProjection.logicals(for: .cancelModifiers) == [.cancelHotkeyShape])
      // #3106: shape only, each role its own logical.
      #expect(SettingsProjection.logicals(for: .pasteLastKeyCode) == [.pasteLastHotkeyShape])
      #expect(SettingsProjection.logicals(for: .pasteLastModifiers) == [.pasteLastHotkeyShape])
      #expect(SettingsProjection.logicals(for: .copyLastKeyCode) == [.copyLastHotkeyShape])
      #expect(SettingsProjection.logicals(for: .copyLastModifiers) == [.copyLastHotkeyShape])
      #expect(SettingsProjection.Logical.pasteLastHotkeyShape.rawValue == "paste_last_hotkey_shape")
      #expect(SettingsProjection.Logical.copyLastHotkeyShape.rawValue == "copy_last_hotkey_shape")
      #expect(
        SettingsProjection.logicals(for: .recordUnpolishedBinding)
          == [.recordUnpolishedHotkeyShape])
      #expect(
        SettingsProjection.Logical.recordUnpolishedHotkeyShape.rawValue
          == "record_unpolished_hotkey_shape")
      #expect(SettingsProjection.logicals(for: .llmModel) == [.llmModel])
      #expect(SettingsProjection.logicals(for: .ollamaModel) == [.llmModel])
      #expect(SettingsProjection.logicals(for: .selectedBackend).isEmpty)
      // #2087: exactly one logical, and it is its own. Routing it to a
      // neighbouring logical would double-count that setting and leave adoption
      // of this one invisible.
      #expect(SettingsProjection.logicals(for: .escapeRecoveryEnabled) == [.escapeRecovery])
      #expect(
        SettingsProjection.logicals(for: .stickyKeysModifierTap) == [.stickyKeysModifierTap])
      #expect(
        SettingsProjection.Logical.stickyKeysModifierTap.rawValue == "sticky_keys_modifier_tap")

      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.stickyKeysModifierTap = true
      telemetry.flush()
      settings.stickyKeysModifierTap = false
      telemetry.flush()
      let stickyDeltas = deltas(box, setting: "sticky_keys_modifier_tap").map {
        "\($0.stringProps["from"] ?? "nil")->\($0.stringProps["to"] ?? "nil")"
      }
      #expect(stickyDeltas == ["off->on", "on->off"])
      // #5393: one logical per provider switch.
      #expect(SettingsProjection.logicals(for: .fasterPolishOpenAI) == [.fasterPolishOpenAI])
      #expect(SettingsProjection.logicals(for: .fasterPolishClaude) == [.fasterPolishClaude])
      #expect(SettingsProjection.Logical.fasterPolishOpenAI.rawValue == "faster_polish_openai")
      #expect(SettingsProjection.Logical.fasterPolishClaude.rawValue == "faster_polish_claude")
      settings.fasterPolishClaude = true
      telemetry.flush()
      #expect(
        deltas(box, setting: "faster_polish_claude").map {
          "\($0.stringProps["from"] ?? "nil")->\($0.stringProps["to"] ?? "nil")"
        } == ["off->on"])
      #expect(deltas(box, setting: "faster_polish_openai").isEmpty)
      let snapshot = SettingsProjection.snapshotConfig(settings, list: CloudModelListSeed.current)
      #expect(snapshot["faster_polish_claude"] == "on" && snapshot["faster_polish_openai"] == "off")
      #expect(
        SettingsProjection.value(
          for: .recordUnpolishedHotkeyShape, settings: settings, list: CloudModelListSeed.current)
          == "unset")
      settings.recordUnpolishedBinding = .keyboard(
        keyCode: ModifierKeyCodes.rightCommand, modifiers: [])
      telemetry.flush()
      settings.recordUnpolishedBinding = .keyboard(keyCode: 97, modifiers: [.control, .option])
      telemetry.flush()
      settings.recordUnpolishedBinding = .unbound
      telemetry.flush()
      let emitted = deltas(box, setting: "record_unpolished_hotkey_shape").map {
        ($0.stringProps["from"], $0.stringProps["to"])
      }
      #expect(emitted.count == 3)
      #expect(emitted[0].0 == "unset" && emitted[0].1 == "modifier_only")
      #expect(emitted[1].0 == "modifier_only" && emitted[1].1 == "chord")
      #expect(emitted[2].0 == "chord" && emitted[2].1 == "unset")
    }

    /// #5005: Record and translate reports its binding's shape like Record without AI Polish, and
    /// the key's language is never sent.
    @Test("Record and translate routes to its own shape only, and its language to nothing")
    func recordTranslatedShapeAndSilentLanguage() {
      #expect(
        SettingsProjection.logicals(for: .recordTranslatedBinding)
          == [.recordTranslatedHotkeyShape])
      #expect(
        SettingsProjection.Logical.recordTranslatedHotkeyShape.rawValue
          == "record_translated_hotkey_shape")
      #expect(SettingsProjection.logicals(for: .translateKeyTarget).isEmpty)

      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.recordTranslatedBinding = .keyboard(
        keyCode: ModifierKeyCodes.rightCommand, modifiers: [])
      telemetry.flush()
      settings.recordTranslatedBinding = .keyboard(keyCode: 17, modifiers: [.control, .option])
      telemetry.flush()
      settings.translateKeyTarget = .german
      telemetry.flush()
      settings.recordTranslatedBinding = .unbound
      telemetry.flush()
      let emitted = deltas(box, setting: "record_translated_hotkey_shape").map {
        ($0.stringProps["from"], $0.stringProps["to"])
      }
      #expect(emitted.count == 3)
      #expect(emitted[0].0 == "unset" && emitted[0].1 == "modifier_only")
      #expect(emitted[1].0 == "modifier_only" && emitted[1].1 == "chord")
      #expect(emitted[2].0 == "chord" && emitted[2].1 == "unset")
      // No delta anywhere carries the language.
      #expect(!box.all.isEmpty)
      for delta in box.all {
        #expect(!delta.stringProps.values.contains("de"), "\(delta.stringProps)")
      }
    }

    /// Discriminates the onboarding fan-out: the suppression branch must clear
    /// pending state and advance the baseline for EVERY returned logical. If that
    /// loop handled only the first, the stale second logical would emit here.
    @Test("Onboarding suppression clears pending state for both toggle logicals")
    func onboardingSuppressionClearsBothLogicals() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }

      // Create pending deltas on both toggle logicals while completed.
      settings.toggleKeyCode = 0  // chord: changes shape AND identity
      // Now drop back into onboarding and write a DIFFERENT identity.
      settings.onboardingState = .settingUp
      settings.toggleKeyCode = ModifierKeyCodes.globe
      telemetry.flush()

      #expect(deltas(box, setting: "toggle_hotkey_shape").isEmpty)
      #expect(deltas(box, setting: "toggle_hotkey_identity").isEmpty)
    }

    /// Snapshot proof through the REAL emit path, not a `snapshotConfig`
    /// reconstruction: `StandingSnapshotBuilder.emit()` -> `settingsSnapshot(...)`
    /// -> the DEBUG hook, whose projection is now derived from the same dictionary
    /// PostHog receives.
    @MainActor
    @Test("The real settings.snapshot carries toggle_hotkey_identity and no raw key code")
    func realSnapshotCarriesIdentity() {
      let suite = TestDefaults.suite("SCT-snap-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      let previousHook = TelemetryService.shared.testEventHook
      defer { TelemetryService.shared.testEventHook = previousHook }

      // The hook is `@Sendable`, so the capture cannot be a local `var`. A locked
      // box is the same shape `StandingSnapshotBuilderTests` already uses.
      final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: CapturedTelemetryEvent?
        func set(_ e: CapturedTelemetryEvent) { lock.withLock { stored = e } }
        var value: CapturedTelemetryEvent? { lock.withLock { stored } }
      }

      func emitSnapshot() -> CapturedTelemetryEvent? {
        let box = Box()
        TelemetryService.shared.testEventHook = { @Sendable event in
          if event.name == "settings.snapshot" { box.set(event) }
        }
        let keychain = KeychainManager()
        StandingSnapshotBuilder(
          settings: settings,
          keychainManager: keychain,
          customWordsCoordinator: CustomWordsCoordinator(),
          permissions: PermissionsService(
            accessibilityReader: { true },
            initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true),
            flagStore: TestDefaults.permissionFlags()),
          cloudModelList: { CloudModelListSeed.current },
          snippetsCount: { 0 }, snippetsKeywordIsDefault: { true }, afterSnippetStartup: { $0() },
          readHasApiKeys: { done in
            done(
              (try? keychain.retrieve(key: KeychainManager.openAIKeyID)) != nil
                || (try? keychain.retrieve(key: KeychainManager.geminiKeyID)) != nil
                || (try? keychain.retrieve(key: KeychainManager.claudeKeyID)) != nil)
          }
        ).emit()
        return box.value
      }

      // Default install: the shipped default is Right Option, so a snapshot taken
      // before any bind must say so. Without this, a classifier that returned
      // `globe` unconditionally would still pass the Globe case below.
      let atDefault = emitSnapshot()
      #expect(atDefault?.stringProps["toggle_hotkey_identity"] == "right_option")

      // #2087: the standing snapshot must carry the Escape Recovery BASELINE.
      // Deltas alone cannot reconstruct a user's config query-side — they say
      // what changed, not where it started — so a setting present in the delta
      // stream but absent from the snapshot reads as never adopted by anyone who
      // had it on before the window. Adding `.escapeRecovery` to the snapshot
      // exclusion set would do exactly that while every delta test stayed green.
      #expect(
        atDefault?.stringProps["escape_recovery"] == "on",
        "the shipped default must appear in the baseline, not only in deltas")

      settings.escapeRecoveryEnabled = false
      #expect(
        emitSnapshot()?.stringProps["escape_recovery"] == "off",
        "the baseline must track the setting, not report a constant")

      // #2480: the Dock switch's baseline, default and changed, on the same real path.
      #expect(atDefault?.stringProps["show_in_dock"] == "on")
      settings.showInDock = false
      #expect(emitSnapshot()?.stringProps["show_in_dock"] == "off")

      // #3441: the menu bar update alert switch's baseline, default and changed.
      #expect(atDefault?.stringProps["menu_bar_update_alert"] == "on")
      settings.showMenuBarUpdateAlert = false
      #expect(emitSnapshot()?.stringProps["menu_bar_update_alert"] == "off")

      settings.toggleKeyCode = ModifierKeyCodes.globe
      let afterBind = emitSnapshot()
      #expect(afterBind?.stringProps["toggle_hotkey_identity"] == "globe")
      #expect(afterBind?.stringProps["toggle_hotkey_shape"] == "modifier_only")

      // The privacy boundary needs EVERY bucket checked, not just one value and
      // not just the string bucket. Asserting "globe" has no digit would miss a
      // separate `toggle_key_code` property beside it, and checking only
      // `stringProps` would miss it too, because a raw key code is an Int and
      // lands in `intProps`.
      let allKeys =
        Set((afterBind?.stringProps ?? [:]).keys)
        .union((afterBind?.intProps ?? [:]).keys)
        .union((afterBind?.doubleProps ?? [:]).keys)
        .union((afterBind?.boolProps ?? [:]).keys)
      #expect(!allKeys.contains("key_code"))
      #expect(!allKeys.contains("toggle_key_code"))
      #expect(
        allKeys.allSatisfy { !$0.contains("key_code") },
        "no snapshot property in any bucket may carry a raw key code")
    }

    @Test("A→B→A net no-op emits nothing")
    func noOpBurst() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.recordingMode = .toggle
      settings.recordingMode = .pushToTalk  // back to launch default
      telemetry.flush()
      #expect(deltas(box, setting: "recording_mode").isEmpty)
    }

    @Test("A→B→C coalesces to one delta from A to C")
    func coalesceToSingle() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      // appearance has three values; default is .system.
      settings.appearancePreference = .light
      settings.appearancePreference = .dark
      telemetry.flush()
      let d = deltas(box, setting: "appearance")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "system")
      #expect(d.first?.stringProps["to"] == "dark")
      #expect(d.first?.stringProps["source"] == "user")
    }

    @Test("overlay pill position emits a delta (#1341)")
    func overlayPillPositionDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.overlayPillPosition = .bottom
      telemetry.flush()
      let d = deltas(box, setting: "overlay_pill_position")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "top")
      #expect(d.first?.stringProps["to"] == "bottom")
    }

    // #4473: loses the EG-1 size adoption signal (and the snapshot field) if routing breaks.
    @Test("the EG-1 size key routes to exactly its one logical")
    func egOneSizeRoutes() {
      #expect(SettingsProjection.logicals(for: .egOneSize) == [.egOneSize])
      #expect(SettingsProjection.Logical.egOneSize.rawValue == "eg1_size")
    }

    // #4473: loses the only record of which size people choose if the delta stops firing.
    @Test("choosing another EG-1 size emits one eg1_size delta from full to mini")
    func egOneSizeChangeDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.selectEGOneSize(.mini)
      telemetry.flush()
      let d = deltas(box, setting: "eg1_size")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "full")
      #expect(d.first?.stringProps["to"] == "mini")
      #expect(d.first?.stringProps["source"] == "user")
    }

    // #4473: a size flipped and flipped back would read as a choice if this stopped coalescing.
    @Test("an EG-1 size A to B to A emits nothing")
    func egOneSizeRoundTripIsSilent() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.selectEGOneSize(.mini)
      settings.selectEGOneSize(.full)
      telemetry.flush()
      #expect(deltas(box, setting: "eg1_size").isEmpty)
    }

    // #4473: every fresh install would report a fake size change at launch if this broke.
    @Test("the first-launch size resolution, run before the observer exists, emits nothing")
    func egOneSizeResolutionAtLaunchIsSilent() {
      let suite = TestDefaults.suite("SCT-egsize-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      // Launch order: the size resolves at launch, before onboarding completes. Completing
      // onboarding copies the dictation engine into meeting summaries; since #4528 D1 a fresh
      // install's engine is EG-1, so completing first would make this user look like an existing
      // EG-1 user and resolve the full size.
      settings.resolveEGOneSizeIfNeeded(hasEGOneInstallRecord: false, recommendation: .micro)
      settings.onboardingState = .completed
      #expect(settings.egOneSize == .micro)
      let telemetry = SettingsChangeTelemetry(
        settings: settings, cloudModelList: { CloudModelListSeed.current }, emitBaseline: {})
      settings.onChange = { [weak telemetry] key in telemetry?.handle(key) }
      let box = DeltaBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "settings.changed" { box.add(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      telemetry.flush()
      #expect(box.all.isEmpty, "nothing emitted: \(box.all)")

      // The baseline holds the RESOLVED value: a later user change reports from micro.
      settings.selectEGOneSize(.full)
      telemetry.flush()
      let d = deltas(box, setting: "eg1_size")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "micro")
      #expect(d.first?.stringProps["to"] == "full")
    }

    @Test("S1-mini control picks emit one delta per axis, as the trained token (#2649)")
    func s1ControlDeltas() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.s1MiniStyling = .formal
      settings.s1MiniStructure = .prose
      settings.s1MiniContext = .email
      telemetry.flush()
      for (setting, from, to) in [
        ("s1_styling", "semi-formal", "formal"),
        ("s1_structure", "lists", "prose"),
        ("s1_context", "general", "email"),
      ] {
        let d = deltas(box, setting: setting)
        let why = Comment(rawValue: setting)
        #expect(d.count == 1, why)
        #expect(d.first?.stringProps["from"] == from, why)
        #expect(d.first?.stringProps["to"] == to, why)
        #expect(d.first?.stringProps["source"] == "user", why)
      }
    }

    @Test("recording sound settings emit deltas and project correctly (#1342)")
    func recordingSoundsDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      // Written to the NON-default value in both cases: sounds ship ON, so a
      // write of `true` produces no delta at all and every assertion below would
      // be measuring an event that was never emitted.
      settings.playRecordingSounds = false
      settings.recordingSoundPairing = .velvetTap
      telemetry.flush()

      let enabledDeltas = deltas(box, setting: "play_recording_sounds")
      #expect(enabledDeltas.count == 1)
      #expect(enabledDeltas.first?.stringProps["from"] == "on")
      #expect(enabledDeltas.first?.stringProps["to"] == "off")

      let pairingDeltas = deltas(box, setting: "recording_sound_pairing")
      #expect(pairingDeltas.count == 1)
      #expect(pairingDeltas.first?.stringProps["from"] == "whisperTick")
      #expect(pairingDeltas.first?.stringProps["to"] == "velvetTap")

      #expect(
        SettingsProjection.value(
          for: .playRecordingSounds, settings: settings, list: CloudModelListSeed.current) == "off")
      #expect(
        SettingsProjection.value(
          for: .recordingSoundPairing, settings: settings, list: CloudModelListSeed.current)
          == "velvetTap")
    }

    @Test("Show app in Dock emits one on/off delta (#2480)")
    func showInDockDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      // To the NON-default value: it ships ON, so writing `true` emits nothing.
      settings.showInDock = false
      telemetry.flush()

      let d = deltas(box, setting: "show_in_dock")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "on")
      #expect(d.first?.stringProps["to"] == "off")
      #expect(d.first?.stringProps["source"] == "user")
    }

    @Test("Update alert in menu bar emits one on/off delta (#3441)")
    func menuBarUpdateAlertDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      // To the NON-default value: it ships ON, so writing `true` emits nothing.
      settings.showMenuBarUpdateAlert = false
      telemetry.flush()

      let d = deltas(box, setting: "menu_bar_update_alert")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "on")
      #expect(d.first?.stringProps["to"] == "off")
      #expect(d.first?.stringProps["source"] == "user")
    }

    @Test("Other audio while dictating emits one delta carrying only the mode (#1413)")
    func otherAudioDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.otherAudioWhileDictating = .pauseMusic
      telemetry.flush()

      let modeDeltas = deltas(box, setting: "other_audio_while_dictating")
      #expect(modeDeltas.count == 1)
      #expect(modeDeltas.first?.stringProps["from"] == "nothing")
      #expect(modeDeltas.first?.stringProps["to"] == "pauseMusic")
      #expect(
        SettingsProjection.value(
          for: .otherAudioWhileDictating, settings: settings, list: CloudModelListSeed.current)
          == "pauseMusic")
    }

    @Test("Two settings in one window emit two deltas")
    func twoSettingsTwoDeltas() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.recordingMode = .toggle
      settings.autoCopyToClipboard = false
      telemetry.flush()
      #expect(deltas(box, setting: "recording_mode").count == 1)
      #expect(deltas(box, setting: "auto_copy").count == 1)
      #expect(deltas(box, setting: "auto_copy").first?.stringProps["to"] == "off")
    }

    @Test("Hotkey keyCode-only change within the same shape emits nothing")
    func hotkeySameShapeNoOp() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      // Default toggle keyCode is right Option (modifier-only). Switch to left
      // Option (also modifier-only) — the projected shape is unchanged.
      settings.toggleKeyCode = ModifierKeyCodes.leftOption
      telemetry.flush()
      #expect(deltas(box, setting: "toggle_hotkey_shape").isEmpty)
    }

    @Test("Hotkey shape transition emits one shape-only delta")
    func hotkeyShapeTransition() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.toggleKeyCode = 49  // Space — a regular key → chord
      telemetry.flush()
      let d = deltas(box, setting: "toggle_hotkey_shape")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "modifier_only")
      #expect(d.first?.stringProps["to"] == "chord")
    }

    @Test("Hotkey keyCode + modifiers in one edit emit one grouped delta")
    func hotkeyGroupedKeyAndModifiers() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.toggleKeyCode = 49  // Space
      settings.toggleModifiers = .option
      telemetry.flush()
      #expect(deltas(box, setting: "toggle_hotkey_shape").count == 1)
    }

    @Test("System model auto-correction is tagged source=system, not suppressed")
    func systemWriteTagged() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      // #4353 D1: discovery no longer rewrites a remembered cloud pick, so the remaining
      // auto-correction is Ollama's: an armed model the daemon lacks is repaired to an
      // installed one under the isApplyingSystemWrite flag.
      settings.llmProvider = .ollama
      settings.ollamaModel = "mistral"
      settings.llmModel = "mistral"
      telemetry.flush()
      box.clear()  // drop the provider-switch deltas; isolate the discovery write
      settings.applyDiscoveredModels(
        [
          LLMModelInfo(
            id: "llama3.2", displayName: "llama3.2", provider: .ollama, availability: .available,
            isRemote: false)
        ], for: .ollama)  // → "llama3.2", system
      telemetry.flush()
      let d = deltas(box, setting: "llm_model")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["source"] == "system")
      #expect(d.first?.stringProps["to"] == "llama3.2")
    }

    @Test("Onboarding-time writes are suppressed but advance the baseline")
    func onboardingSuppressedThenBaseline() {
      let (settings, telemetry, box, _) = makeHarness(onboarding: .needsPermissions)
      defer { TelemetryService.shared.testEventHook = nil }
      settings.recordingMode = .toggle  // onboarding write → suppressed
      telemetry.flush()
      #expect(deltas(box, setting: "recording_mode").isEmpty)
      // Complete onboarding, then a real change emits from the suppressed value.
      settings.onboardingState = .completed
      settings.recordingMode = .pushToTalk
      telemetry.flush()
      let d = deltas(box, setting: "recording_mode")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "toggle")  // baseline advanced
      #expect(d.first?.stringProps["to"] == "pushToTalk")
    }

    @Test("Onboarding completion re-seeds baseline for a derived projection")
    func onboardingCompletionReseedsDerivedProjection() {
      let (settings, telemetry, box, _) = makeHarness(onboarding: .needsPermissions)
      defer { TelemetryService.shared.testEventHook = nil }
      // During onboarding: OpenAI (model canonicalizes → gpt-4o-mini), then Ollama
      // — the latter does NOT rewrite llmModel, but the EFFECTIVE model flips to
      // the default ollamaModel with no `.llmModel`/`.ollamaModel` fire.
      // committedBaseline[llm_model] would stay stale ("gpt-4o-mini") without the
      // completion re-seed.
      //
      // Read off the fresh harness rather than restated. It was hardcoded as "llama3.2",
      // and changing the shipped default (#1950) broke a test whose subject is the
      // RE-SEED, not the identity of the default — the value is incidental to everything
      // this case asserts. Taken from the settings object instead of the defaults enum
      // because that enum is internal to its module, and because the live value is what
      // the projection will actually read.
      let defaultOllamaModel = settings.ollamaModel
      #expect(!defaultOllamaModel.isEmpty, "the harness must start with a default model")
      settings.llmProvider = .openAI
      settings.llmProvider = .ollama
      // snapshot (llm_model = the default Ollama model) + re-seed
      settings.onboardingState = .completed
      box.clear()
      // Post-onboarding: back to OpenAI → no model chosen yet (#4353 D2), projected "none".
      // Must emit a real delta, NOT be skipped against a stale baseline.
      settings.llmProvider = .openAI
      telemetry.flush()
      let d = deltas(box, setting: "llm_model")
      #expect(d.count == 1)
      // re-seeded from the effective Ollama model
      #expect(d.first?.stringProps["from"] == defaultOllamaModel)
      #expect(d.first?.stringProps["to"] == "none")
    }

    @Test("Onboarding completion emits the baseline exactly once")
    func onboardingCompletionBaselineOnce() {
      // Bind `telemetry`: the onChange closure captures it weakly, so the
      // observer must be held for the duration (as the bootstrapper holds it).
      let (settings, telemetry, _, spy) = makeHarness(onboarding: .needsPermissions)
      defer { TelemetryService.shared.testEventHook = nil }
      settings.onboardingState = .completed
      #expect(spy.count == 1)
      // A later unrelated change does not re-fire the baseline.
      settings.recordingMode = .toggle
      #expect(spy.count == 1)
      _ = telemetry  // keep alive past the final assertion
    }

    @Test("Ollama pick: the llm_model + ollamaModel mirror coalesce to one delta")
    func ollamaMirrorCoalescesToOneDelta() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.llmProvider = .ollama  // canonicalizes effective model → the default ollamaModel
      telemetry.flush()
      box.clear()
      // Reproduce the production mirror: the picker writes llmModel, then
      // PipelineSettingsSync mirrors it into ollamaModel. Both map to the one
      // `llm_model` logical → exactly ONE coalesced delta to the effective model.
      settings.llmModel = "mistral"  // a DIFFERENT shipped-catalog id
      settings.ollamaModel = "mistral"  // the mirror (now instrumented, coalesced)
      telemetry.flush()
      let d = deltas(box, setting: "llm_model")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["to"] == "mistral")
    }

    @Test("Ollama projection reads the effective ollamaModel, not a stale llmModel")
    func ollamaReadsEffectiveModel() {
      let suite = TestDefaults.suite("SCT-eff-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      settings.llmProvider = .ollama
      // Simulate the lag: llmModel still holds a cloud id, ollamaModel is the real one.
      settings.llmModel = "gpt-4o-mini"
      settings.ollamaModel = "llama3.2"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "llama3.2")
    }

    @Test("EG-1 projection: published verbatim, lookalikes get the fixed variant label (#1269)")
    func egOneProjectionTiers() {
      func project(_ model: String) -> String? {
        let suite = TestDefaults.suite("SCT-eg1-\(UUID().uuidString)")!
        let settings = SettingsManager(defaults: suite)
        settings.llmProvider = .ollama
        settings.ollamaModel = model
        return SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current)
      }
      // Published first-party name: verbatim (canonicalized).
      #expect(project("eg-1") == "eg-1")
      #expect(project("eg-1:latest") == "eg-1")
      // First-party TAG (ours, but the tagged form isn't a published catalog name):
      // fixed literal, never the raw tag string.
      #expect(project("eg-1:q4") == "eg-1-variant")
      // User-controlled lookalikes are NOT first-party (cloud review r3): custom,
      // never verbatim, never the family label.
      #expect(project("eg-1-q4") == "custom")
      #expect(project("eg-1-acme-client") == "custom")
      #expect(project("eg-10") == "custom")
      // Everything else: custom.
      #expect(project("someones-finetune") == "custom")
    }

    /// #1770: the allowlist stopped at Gemini 2.5, so every 3.x user's
    /// configured model reconstructed as `custom` and the generation was
    /// invisible in settings snapshots. Public model names only — this is
    /// cardinality, not content.
    @Test("Gemini 3.x ids are recognised, and unknown ids still collapse to custom")
    func geminiThreeIsRecognised() {
      func project(_ model: String) -> String? {
        let suite = TestDefaults.suite("SCT-g3-\(UUID().uuidString)")!
        let settings = SettingsManager(defaults: suite)
        settings.llmProvider = .gemini
        settings.llmModel = model
        return SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current)
      }
      for id in [
        "gemini-3.6-flash", "gemini-3.5-flash", "gemini-3.5-flash-lite",
        "gemini-3.7-flash",
        "gemini-3.1-flash-lite", "gemini-3.1-flash-lite-preview",
        "gemini-3.1-pro-preview", "gemini-3.1-pro-preview-customtools",
        "gemini-3-flash-preview",
      ] {
        #expect(project(id) == id, "\(id) is offered by the picker and must not read as custom")
      }
      // The deny-by-default anchor still holds: anything unlisted is `custom`,
      // so no private or unknown string can leak through this dimension.
      #expect(project("gemini-4.0-flash-imaginary") == "custom")
      #expect(project("gemini-my-private-tune") == "custom")
    }

    @Test("Ollama discovery correction emits one source=system delta")
    func ollamaDiscoveryIsSystem() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.llmProvider = .ollama
      telemetry.flush()
      box.clear()
      // Discovery finds the current model unavailable and swaps it (writes both
      // llmModel and ollamaModel under the system flag) — one coalesced delta.
      settings.applyDiscoveredModels(
        [
          LLMModelInfo(
            id: "mistral", displayName: "M", provider: .ollama, availability: .available,
            isRemote: false)
        ],
        for: .ollama)
      telemetry.flush()
      let d = deltas(box, setting: "llm_model")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["to"] == "mistral")
      #expect(d.first?.stringProps["source"] == "system")
    }

    @Test("Turning polish off refreshes llm_model to `none` (provider-derived)")
    func providerOffRefreshesModel() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.llmProvider = .openAI
      // #4353 D2: nothing is preselected, so a pick is made to give the projection a value.
      settings.llmModel = "gpt-4o-mini"
      telemetry.flush()
      box.clear()
      settings.llmProvider = LLMProvider.none  // no llmModel write, but projection → none
      telemetry.flush()
      let d = deltas(box, setting: "llm_model")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["to"] == "none")
      #expect(d.first?.stringProps["source"] == "user")
    }

    @Test("Provider-switch model canonicalization is tagged user, not system")
    func providerSwitchCanonicalizationIsUser() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.llmProvider = .openAI
      telemetry.flush()
      box.clear()
      settings.llmProvider = .appleIntelligence  // canonicalizes llmModel → apple-intelligence
      telemetry.flush()
      let d = deltas(box, setting: "llm_model")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["to"] == "apple-intelligence")
      // A provider switch is a user gesture — its model canonicalization reads
      // `user`, consistent with the OpenAI→None turn-off path (Codex r5). Only
      // async `applyDiscoveredModels` is `system`.
      #expect(d.first?.stringProps["source"] == "user")
    }

    @Test("System discovery inside a provider-switch window wins the source (last-writer)")
    func discoveryWithinProviderWindowIsSystem() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.llmProvider = .openAI
      telemetry.flush()
      box.clear()
      // User switches provider (enqueues llm_model=user via the derived refresh),
      // then fast async discovery corrects the model to "mistral" WITHIN the same
      // 500 ms debounce window. The final value came from the system write.
      settings.llmProvider = .ollama
      settings.applyDiscoveredModels(
        [
          LLMModelInfo(
            id: "mistral", displayName: "M", provider: .ollama, availability: .available,
            isRemote: false)
        ],
        for: .ollama)
      telemetry.flush()
      let d = deltas(box, setting: "llm_model")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["to"] == "mistral")
      #expect(d.first?.stringProps["source"] == "system")  // last writer = discovery
    }

    @Test("A custom local Ollama model collapses to `custom`")
    func customModelProjection() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.llmProvider = .ollama
      telemetry.flush()
      box.clear()
      settings.ollamaModel = "my-private-finetune"  // the effective Ollama model
      telemetry.flush()
      #expect(deltas(box, setting: "llm_model").first?.stringProps["to"] == "custom")
    }

    @Test("A `:latest` Ollama tag canonicalizes to its catalog name, not custom")
    func ollamaLatestTagCanonicalizes() {
      let suite = TestDefaults.suite("SCT-canon-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      settings.llmProvider = .ollama
      settings.ollamaModel = "llama3.2:latest"  // standard install tag
      // Canonicalizes to the catalog's "llama3.2" — NOT reported as "custom".
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "llama3.2")
      // A non-catalog private pull still collapses to custom.
      settings.ollamaModel = "my-private:latest"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "custom")
    }

    @Test("Cloud projection is deny-by-default: stale/private id → custom, known id passes")
    func cloudDenyByDefault() {
      let suite = TestDefaults.suite("SCT-cloud-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      settings.llmProvider = .openAI
      // P1 leak scenario: a private Ollama name carried over before discovery
      // corrects llmModel. It is NOT on the cloud allowlist → custom, never raw.
      settings.llmModel = "acme-internal-finetune"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "custom")
      // A recognized public cloud id passes through.
      settings.llmModel = "gpt-4o-mini"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "gpt-4o-mini")
      // A dated snapshot of a known model normalizes to its base id.
      settings.llmModel = "gpt-5-mini-2025-08-07"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "gpt-5-mini")
    }

    @Test(
      "Claude projection: compact-dated snapshot normalizes to base id, non-date suffix does not (#158)"
    )
    func claudeDatedSnapshotProjection() {
      let suite = TestDefaults.suite("SCT-claude-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      settings.llmProvider = .claude
      // A recognized public cloud id passes through verbatim.
      settings.llmModel = "claude-haiku-4-5"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current)
          == "claude-haiku-4-5")
      // Anthropic's dated snapshot uses a COMPACT, undashed suffix (-YYYYMMDD),
      // a different shape from OpenAI/Gemini's dashed -YYYY-MM-DD — both forms
      // must normalize to the same allowlisted base id.
      settings.llmModel = "claude-haiku-4-5-20251001"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current)
          == "claude-haiku-4-5")
      settings.llmModel = "claude-opus-4-1-20250805"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "claude-opus-4-1"
      )
      // Negative: an ordinary non-date numeric segment must NOT be truncated —
      // widening the regex to match compact dates must not over-match.
      settings.llmModel = "claude-haiku-4-5-thinking"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "custom")
    }

    @Test("EG-1's fixed literal never leaks into a cloud provider's model")
    func egOneLiteralSweptOnProviderSwitch() {
      let suite = TestDefaults.suite("SCT-eg1sweep-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      // Apple Intelligence → EG-1 pins the fixed literal.
      settings.llmProvider = .appleIntelligence
      settings.llmProvider = .egOne
      #expect(settings.effectiveLLMModel == LLMProvider.egOneModelName)
      // Switching to a cloud provider must sweep the literal (#1271 Codex r7: "eg-1" reached
      // OpenAI as a model name and every polish call failed until discovery repaired it).
      // #4353 D2: swept to empty ("Choose a model"); no provider has a preselected default.
      settings.llmProvider = .openAI
      #expect(settings.llmModel == "")
      settings.llmProvider = .egOne
      settings.llmProvider = .gemini
      #expect(settings.llmModel == "")
    }

    @Test("#4353 an empty cloud model projects as none; a following import stays follows_dictation")
    func emptyCloudModelProjectsNone() {
      let settings = SettingsManager(defaults: TestDefaults.suite("SCT-4353-\(UUID().uuidString)")!)
      for provider in [LLMProvider.openAI, .gemini, .claude] {
        settings.llmProvider = provider
        settings.llmModel = ""
        #expect(
          SettingsProjection.value(
            for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "none")
        #expect(
          SettingsProjection.value(
            for: .fileImportLLMModel, settings: settings, list: CloudModelListSeed.current)
            == "follows_dictation")
        settings.fileImportLLMProvider = provider
        settings.fileImportLLMModel = ""
        #expect(
          SettingsProjection.value(
            for: .fileImportLLMModel, settings: settings, list: CloudModelListSeed.current)
            == "none")
        settings.fileImportLLMProvider = nil
      }
      // A nonempty custom id is still redacted, never sent.
      settings.llmProvider = .openAI
      settings.llmModel = "gpt-private-finetune"
      #expect(
        SettingsProjection.value(
          for: .llmModel, settings: settings, list: CloudModelListSeed.current) == "custom")
    }

    @Test("Language lock projects to mode only, never the code")
    func languageModeProjection() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.languageMode = .locked("de")
      telemetry.flush()
      let d = deltas(box, setting: "language_mode")
      #expect(d.first?.stringProps["from"] == "auto")
      #expect(d.first?.stringProps["to"] == "locked")  // no "de"
    }

    @Test("Sensitivity slider projects to a bucket")
    func sensitivityBucketProjection() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.vadSensitivity = 0.9
      telemetry.flush()
      let d = deltas(box, setting: "vad_sensitivity")
      #expect(d.first?.stringProps["from"] == "medium")  // 0.5 default
      #expect(d.first?.stringProps["to"] == "high")
    }

    @Test("A non-instrumented key (selected_backend) emits no delta")
    func adversarialNonInstrumented() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.selectedBackend = settings.selectedBackend == .parakeet ? .whisper : .parakeet
      telemetry.flush()
      #expect(box.all.isEmpty)
    }

    @Test("Observer keeps emitting while strongly held (retention)")
    func strongRetentionEmits() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      // `telemetry` is held by this scope (as the bootstrapper holds it). The
      // onChange closure captures it weakly; emission must still happen.
      settings.wordCorrectionEnabled = false
      telemetry.flush()
      #expect(deltas(box, setting: "word_correction").count == 1)
    }

    // MARK: - #3765 dev control door attribution

    private static let noContext = DevControlSettings.WriteContext(
      modelCatalog: { DevControlSettings.ModelCatalog(provider: nil, models: []) },
      loadCachedModelCatalog: { _ in }, cloudModelList: { CloudModelListSeed.current },
      connectedInputUIDs: { [] }, inputChannelCounts: { [:] }, pillWordsCapability: { .available })

    /// Starts `model_unload_policy` at a known value with nothing pending, so each test
    /// below moves among three distinct projected values.
    private func harnessAtNever() -> (SettingsManager, SettingsChangeTelemetry, DeltaBox) {
      let (settings, telemetry, box, _) = makeHarness()
      settings.modelUnloadPolicy = .never
      telemetry.flush()
      box.clear()
      return (settings, telemetry, box)
    }

    private func doorWrite(
      _ settings: SettingsManager, _ policy: ModelUnloadPolicy, force: Bool = false
    ) {
      let outcome = DevControlSettings.write(
        .modelUnloadPolicy, value: policy.rawValue, force: force, context: Self.noContext,
        to: settings)
      #expect(outcome == .written(forced: force))
    }

    @Test("an ordinary or forced door write is attributed dev_control")
    func doorWritesAreDevControl() {
      for force in [false, true] {
        let (settings, telemetry, box) = harnessAtNever()
        defer { TelemetryService.shared.testEventHook = nil }
        doorWrite(settings, .tenMinutes, force: force)
        telemetry.flush()
        let d = deltas(box, setting: "model_unload_policy")
        #expect(d.count == 1)
        #expect(d.first?.stringProps["from"] == "never")
        #expect(d.first?.stringProps["to"] == "tenMinutes")
        #expect(d.first?.stringProps["source"] == "dev_control")
        #expect(settings.isDevControlWrite == false)
      }
    }

    @Test("#3853: the polish helper unload choice is its own telemetry setting, default never")
    func localPolishUnloadPolicyIsReported() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      #expect(settings.localPolishUnloadPolicy == .never)
      telemetry.flush()
      box.clear()
      settings.localPolishUnloadPolicy = .fiveMinutes
      telemetry.flush()
      let d = deltas(box, setting: "local_polish_unload_policy")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "never")
      #expect(d.first?.stringProps["to"] == "fiveMinutes")
      // The speech model's setting is a different row and did not move.
      #expect(deltas(box, setting: "model_unload_policy").isEmpty)
    }

    @Test("last writer wins: a user write after a door write in one window is user")
    func doorThenUserIsUser() {
      let (settings, telemetry, box) = harnessAtNever()
      defer { TelemetryService.shared.testEventHook = nil }
      doorWrite(settings, .tenMinutes)
      settings.modelUnloadPolicy = .fifteenMinutes
      telemetry.flush()
      let d = deltas(box, setting: "model_unload_policy")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "never")
      #expect(d.first?.stringProps["to"] == "fifteenMinutes")
      #expect(d.first?.stringProps["source"] == "user")
    }

    @Test("last writer wins: a door write after a user write in one window is dev_control")
    func userThenDoorIsDevControl() {
      let (settings, telemetry, box) = harnessAtNever()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.modelUnloadPolicy = .tenMinutes
      doorWrite(settings, .fifteenMinutes)
      telemetry.flush()
      let d = deltas(box, setting: "model_unload_policy")
      #expect(d.count == 1)
      #expect(d.first?.stringProps["from"] == "never")
      #expect(d.first?.stringProps["to"] == "fifteenMinutes")
      #expect(d.first?.stringProps["source"] == "dev_control")
    }

    @Test("a door write that returns to the starting value emits nothing")
    func doorNetNoOp() {
      let (settings, telemetry, box) = harnessAtNever()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.modelUnloadPolicy = .tenMinutes
      doorWrite(settings, .never)
      telemetry.flush()
      #expect(deltas(box, setting: "model_unload_policy").isEmpty)
    }

    @Test("writes outside the door stay user or system; the door wins when both flags are set")
    func sourcesOutsideAndPrecedence() {
      let (settings, telemetry, box) = harnessAtNever()
      defer { TelemetryService.shared.testEventHook = nil }
      doorWrite(settings, .tenMinutes)
      telemetry.flush()
      settings.modelUnloadPolicy = .fifteenMinutes
      telemetry.flush()
      settings.isApplyingSystemWrite = true
      settings.modelUnloadPolicy = .sixtyMinutes
      settings.isApplyingSystemWrite = false
      telemetry.flush()
      settings.isApplyingSystemWrite = true
      doorWrite(settings, .twoMinutes)
      settings.isApplyingSystemWrite = false
      telemetry.flush()
      let sources = deltas(box, setting: "model_unload_policy").map { $0.stringProps["source"] }
      #expect(sources == ["dev_control", "user", "system", "dev_control"])
    }

    @Test("a forced provider change attributes its synchronous model canonicalization to the door")
    func providerConsequenceIsDevControl() {
      let (settings, telemetry, box, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      settings.llmProvider = .openAI
      // #4353 D2: nothing is preselected, so a pick gives the model projection a value to leave.
      settings.llmModel = "gpt-4o-mini"
      telemetry.flush()
      box.clear()
      let before = SettingsProjection.value(
        for: .llmModel, settings: settings, list: CloudModelListSeed.current)
      #expect(
        DevControlSettings.forceWrite(.llmProvider, value: "none", to: settings)
          == .written(forced: true))
      telemetry.flush()
      let provider = deltas(box, setting: "llm_provider")
      #expect(provider.count == 1)
      #expect(provider.first?.stringProps["source"] == "dev_control")
      let model = deltas(box, setting: "llm_model")
      #expect(model.count == 1)
      #expect(model.first?.stringProps["from"] == before)
      #expect(model.first?.stringProps["source"] == "dev_control")
    }

    @Test("the attribution flag is restored after a write and a refusal, from false and from true")
    func attributionFlagRestores() {
      let (settings, _, _, _) = makeHarness()
      defer { TelemetryService.shared.testEventHook = nil }
      for prior in [false, true] {
        settings.isDevControlWrite = prior
        doorWrite(settings, prior ? .tenMinutes : .fifteenMinutes)
        #expect(settings.isDevControlWrite == prior)
        let refused = DevControlSettings.write(
          .modelUnloadPolicy, value: "nope", force: false, context: Self.noContext, to: settings)
        #expect(refused.code == "badValue")
        #expect(settings.isDevControlWrite == prior)
        let refusedForce = DevControlSettings.forceWrite(.modelUnloadPolicy, value: 3, to: settings)
        #expect(refusedForce == .badValue("wrong type or unknown value"))
        #expect(settings.isDevControlWrite == prior)
      }
      settings.isDevControlWrite = false
    }
  }

#endif
