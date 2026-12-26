import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprLLM

#if DEBUG

  /// Telemetry Bible Phase 0 (#1169): the `StandingSnapshotBuilder` seam is a
  /// behavior-preserving extraction of the former inline launch emission. This
  /// pins that `emit()` sends `settings.snapshot` with the current settings
  /// values, so a later Phase-3/4 extension can't silently change the launch
  /// payload. Body is synchronous (set hook -> emit -> read -> restore, no
  /// await), so the process-global `testEventHook` is flake-immune per
  /// swift-patterns RULE: tests-no-process-global-mutable-delegate.
  @Suite("Standing snapshot builder", .serialized)
  struct StandingSnapshotBuilderTests {
    final class EventBox: @unchecked Sendable {
      private let lock = NSLock()
      private var stored: CapturedTelemetryEvent?
      func set(_ event: CapturedTelemetryEvent) { lock.withLock { stored = event } }
      var value: CapturedTelemetryEvent? { lock.withLock { stored } }
    }

    @MainActor
    @Test("emit() sends settings.snapshot carrying the current settings values")
    func emitSendsSnapshotWithCurrentValues() {
      let suite = TestDefaults.suite("StandingSnapshotBuilderTests-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      let customWords = CustomWordsCoordinator()
      // Phase 3 (#1172): inject a granted Accessibility reader so the posture
      // field is deterministic; microphone status is the machine's real value.
      let permissions = PermissionsService(
        accessibilityReader: { true },
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())
      let keychain = KeychainManager()
      let builder = StandingSnapshotBuilder(
        settings: settings,
        keychainManager: keychain,
        customWordsCoordinator: customWords,
        permissions: permissions, cloudModelList: { CloudModelListSeed.current },
        snippetsCount: { 0 }, snippetsKeywordIsDefault: { true }, afterSnippetStartup: { $0() },
        readHasApiKeys: { done in
          done(
            (try? keychain.retrieve(key: KeychainManager.openAIKeyID)) != nil
              || (try? keychain.retrieve(key: KeychainManager.geminiKeyID)) != nil
              || (try? keychain.retrieve(key: KeychainManager.claudeKeyID)) != nil)
        }
      )

      let box = EventBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "settings.snapshot" { box.set(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      builder.emit()

      guard let event = box.value else {
        Issue.record("Expected settings.snapshot event")
        return
      }
      #expect(event.stringProps["asr_backend"] == settings.selectedBackend.rawValue)
      #expect(event.stringProps["llm_provider"] == settings.llmProvider.rawValue)
      #expect(event.stringProps["recording_mode"] == settings.recordingMode.rawValue)
      #expect(event.boolProps["filler_removal"] == settings.fillerRemovalEnabled)
      #expect(event.intProps["custom_words_count"] == customWords.customWords.count)
      // has_api_keys depends on the machine's Keychain/file backend, so assert
      // presence (not a fixed truth value) to stay deterministic across runs.
      #expect(event.boolProps["has_api_keys"] != nil)
      // Phase 3 (#1172): permission posture fields.
      #expect(event.stringProps["accessibility_status"] == "granted")
      // microphone_status is the machine's real authorization, so assert
      // presence rather than a fixed value.
      #expect(event.stringProps["microphone_status"] != nil)
      #expect(event.boolProps["accessibility_warning_dismissed"] != nil)
    }

    /// A per-key-id in-memory store standing in for the real legacy-file
    /// backend, so `has_api_keys` can be tested deterministically instead of
    /// asserting mere presence against the machine's real Keychain state.
    private final class SingleKeyStore: LegacyKeyFileStorage, @unchecked Sendable {
      let key: String
      let value: String
      init(key: String, value: String) {
        self.key = key
        self.value = value
      }
      func store(key: String, value: String) throws {}
      func retrieve(key: String) throws -> String {
        guard key == self.key else { throw KeyStoreError.retrieveFailed(errSecItemNotFound) }
        return value
      }
      func delete(key: String) throws {}
    }

    @MainActor
    @Test("A Claude-only saved key makes has_api_keys true (#158)")
    func claudeOnlyKeyMakesHasApiKeysTrue() {
      let suite = TestDefaults.suite("StandingSnapshotBuilderTests-\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: suite)
      let keychain = KeychainManager(
        backend: .legacyFiles,
        legacyStore: SingleKeyStore(key: KeychainManager.claudeKeyID, value: "sk-ant-test"))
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
        }
      )

      let box = EventBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "settings.snapshot" { box.set(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      builder.emit()

      guard let event = box.value else {
        Issue.record("Expected settings.snapshot event")
        return
      }
      #expect(event.boolProps["has_api_keys"] == true)
    }

    /// #2997: the snapshot carries the retained snippet STATE, from the closures the
    /// bootstrapper wires to the snippets coordinator. Non-default values on purpose, so a
    /// closure that was never called (and a default that leaked through) cannot pass.
    @MainActor
    @Test("The snapshot carries the snippet count and whether the keyword is the default")
    func snapshotCarriesSnippetState() {
      let suite = TestDefaults.suite("StandingSnapshotBuilderTests-\(UUID().uuidString)")!
      let keychain = KeychainManager()
      let builder = StandingSnapshotBuilder(
        settings: SettingsManager(defaults: suite),
        keychainManager: keychain,
        customWordsCoordinator: CustomWordsCoordinator(),
        permissions: PermissionsService(
          accessibilityReader: { true },
          initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true),
          flagStore: TestDefaults.permissionFlags()),
        cloudModelList: { CloudModelListSeed.current },
        snippetsCount: { 7 }, snippetsKeywordIsDefault: { false }, afterSnippetStartup: { $0() },
        readHasApiKeys: { done in
          done(
            (try? keychain.retrieve(key: KeychainManager.openAIKeyID)) != nil
              || (try? keychain.retrieve(key: KeychainManager.geminiKeyID)) != nil
              || (try? keychain.retrieve(key: KeychainManager.claudeKeyID)) != nil)
        }
      )

      let box = EventBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "settings.snapshot" { box.set(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      builder.emit()

      guard let event = box.value else {
        Issue.record("Expected settings.snapshot event")
        return
      }
      #expect(event.intProps["snippets_count"] == 7)
      #expect(event.boolProps["snippets_keyword_is_default"] == false)
    }

    /// #4930 phase 6: a launch or onboarding snapshot taken while the snippet store is still
    /// loading waits for the published startup and reports the stored count, not zero.
    @MainActor
    @Test("A snapshot asked during snippet startup is emitted after it, with the published count")
    func snapshotWaitsForPublishedSnippetStartup() async throws {
      let suite = TestDefaults.suite("StandingSnapshotBuilderTests-\(UUID().uuidString)")!
      let held = SnippetWorkerHold()
      held.arm()
      let url = TestTemporaryDirectory.url
        .appendingPathComponent("ew-snapshot-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("snippets.json")
      let coordinator = SnippetsCoordinator(manager: held.manager(at: url))
      let builder = StandingSnapshotBuilder(
        settings: SettingsManager(defaults: suite),
        keychainManager: KeychainManager(),
        customWordsCoordinator: CustomWordsCoordinator(),
        permissions: PermissionsService(
          accessibilityReader: { true },
          initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true),
          flagStore: TestDefaults.permissionFlags()),
        cloudModelList: { CloudModelListSeed.current },
        snippetsCount: { coordinator.snippets.count },
        snippetsKeywordIsDefault: { coordinator.keyword == SnippetVocabulary.defaultKeyword },
        afterSnippetStartup: { coordinator.afterStartupPublished($0) })
      let box = EventBox()
      let emitted = BoundedWait.Signal()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "settings.snapshot" {
          box.set(event)
          emitted.fire()
        }
      }
      defer { TelemetryService.shared.testEventHook = nil }
      try await BoundedWait.until(held.hold.reached)

      builder.emit()
      #expect(box.value == nil, "nothing is emitted from before the load")
      held.hold.open()
      try await BoundedWait.until(emitted)

      let event = try #require(box.value)
      #expect(event.intProps["snippets_count"] == SnippetStarters.all.count)
    }

    private final class ThreadRecordingKeyStore: LegacyKeyFileStorage, @unchecked Sendable {
      let key: String
      let value: String
      private let lock = NSLock()
      private var calls: [Bool] = []
      init(key: String, value: String) {
        self.key = key
        self.value = value
      }
      var retrievedOnMain: [Bool] { lock.withLock { calls } }
      func store(key: String, value: String) throws {}
      func retrieve(key: String) throws -> String {
        lock.withLock { calls.append(Thread.isMainThread) }
        guard key == self.key else { throw KeyStoreError.retrieveFailed(errSecItemNotFound) }
        return value
      }
      func delete(key: String) throws {}
    }

    @MainActor
    @Test("Default readHasApiKeys checks Keychain off the main thread")
    func defaultReadHasApiKeysRunsOffMainThread() async throws {
      let suite = TestDefaults.suite("StandingSnapshotBuilderTests-\(UUID().uuidString)")!
      let store = ThreadRecordingKeyStore(key: KeychainManager.claudeKeyID, value: "sk-ant-test")
      let builder = StandingSnapshotBuilder(
        settings: SettingsManager(defaults: suite),
        keychainManager: KeychainManager(backend: .legacyFiles, legacyStore: store),
        customWordsCoordinator: CustomWordsCoordinator(),
        permissions: PermissionsService(
          accessibilityReader: { true },
          initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true),
          flagStore: TestDefaults.permissionFlags()),
        cloudModelList: { CloudModelListSeed.current },
        snippetsCount: { 0 }, snippetsKeywordIsDefault: { true }, afterSnippetStartup: { $0() })
      let box = EventBox()
      let emitted = BoundedWait.Signal()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "settings.snapshot" {
          box.set(event)
          emitted.fire()
        }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      builder.emit()
      try await BoundedWait.until(emitted)

      let event = try #require(box.value)
      #expect(event.boolProps["has_api_keys"] == true)
      #expect(!store.retrievedOnMain.isEmpty)
      #expect(store.retrievedOnMain.allSatisfy { !$0 })
    }
  }

#endif
