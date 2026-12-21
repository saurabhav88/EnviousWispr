import EnviousWisprLLM
import EnviousWisprServices

/// Telemetry Bible Phase 0 (#1169): the single home that builds and emits the
/// standing settings/permission snapshot.
///
/// It emits `settings.snapshot` — a comprehensive baseline of every user-facing
/// setting (Phase 4 #1173), projected privacy-safe via `SettingsProjection`. The
/// ten pre-existing fields stay byte-identical (Phase 0/3 contract); the rest
/// ride in the `config` block. Emitted at launch (`AppLifecycleCoordinator`) AND
/// at onboarding-completion (via the settings funnel), so a long-running app
/// that rarely relaunches still has a current per-user baseline that the
/// `settings.changed` deltas overlay. Phase 3 (#1172) added microphone /
/// Accessibility posture. Telemetry is a limb: this never throws and must not
/// block launch — Keychain reads stay `try?`-guarded so a read failure degrades
/// to `hasApiKeys = false` exactly as before.
@MainActor
struct StandingSnapshotBuilder {
  private let settings: SettingsManager
  private let keychainManager: KeychainManager
  private let customWordsCoordinator: CustomWordsCoordinator
  private let permissions: PermissionsService
  /// #2997: the snippet state, as two closures rather than a second coordinator type, so
  /// this builder keeps one coordinator dependency.
  private let snippetsCount: @MainActor () -> Int
  private let snippetsKeywordIsDefault: @MainActor () -> Bool
  /// #4930 phase 6: runs its argument once the snippet store's startup is published (at once
  /// when it already is). The snapshot reports the real stored count and keyword, never the
  /// empty list a launch moment before the load would show, and never waits on the live
  /// drivers' delivery budget.
  private let afterSnippetStartup: @MainActor (@escaping @MainActor () -> Void) -> Void
  /// #4353 D6: the cloud model list in use now, read once per snapshot.
  private let cloudModelList: @MainActor () -> CloudModelList?

  init(
    settings: SettingsManager,
    keychainManager: KeychainManager,
    customWordsCoordinator: CustomWordsCoordinator,
    permissions: PermissionsService,
    cloudModelList: @escaping @MainActor () -> CloudModelList?,
    snippetsCount: @escaping @MainActor () -> Int,
    snippetsKeywordIsDefault: @escaping @MainActor () -> Bool,
    afterSnippetStartup: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void
  ) {
    self.settings = settings
    self.keychainManager = keychainManager
    self.customWordsCoordinator = customWordsCoordinator
    self.permissions = permissions
    self.cloudModelList = cloudModelList
    self.snippetsCount = snippetsCount
    self.snippetsKeywordIsDefault = snippetsKeywordIsDefault
    self.afterSnippetStartup = afterSnippetStartup
  }

  /// Build the current snapshot values and emit `settings.snapshot`, once both snippet startup
  /// and initial mic/AX permission resolution (+ launch AX dismissal decision) complete within
  /// the 2-second permission deadline.
  func emit() {
    var snippetsDone = false
    var permissionsReady = false
    var emitted = false

    @MainActor
    func tryEmit() {
      guard !emitted, snippetsDone, permissionsReady else { return }
      emitted = true
      emitNow()
    }

    permissions.afterInitialDictationSnapshot(deadline: .now + .seconds(2)) {
      permissionsReady = true
      tryEmit()
    }
    afterSnippetStartup {
      snippetsDone = true
      tryEmit()
    }
  }

  private func emitNow() {
    let s = settings
    let hasKeys =
      (try? keychainManager.retrieve(key: KeychainManager.openAIKeyID)) != nil
      || (try? keychainManager.retrieve(key: KeychainManager.geminiKeyID)) != nil
      || (try? keychainManager.retrieve(key: KeychainManager.claudeKeyID)) != nil
    TelemetryService.shared.settingsSnapshot(
      asrBackend: s.selectedBackend.rawValue,
      llmProvider: s.llmProvider.rawValue,
      recordingMode: s.recordingMode.rawValue,
      fillerRemoval: s.fillerRemovalEnabled,
      customWordsCount: customWordsCoordinator.customWords.count,
      hasApiKeys: hasKeys,
      // Phase 3 (#1172): point-in-time microphone / Accessibility posture. #2549
      // keeps `microphoneStatus` refreshed periodically via the shared permission
      // monitor (not just at launch), so this snapshot is now more likely to
      // reflect an out-of-process mic toggle made while the app kept running.
      microphoneStatus: permissions.microphoneStatusString,
      accessibilityStatus: permissions.accessibilityGranted ? "granted" : "denied",
      accessibilityWarningDismissed: permissions.accessibilityWarningDismissed,
      snippetsCount: snippetsCount(),
      snippetsKeywordIsDefault: snippetsKeywordIsDefault(),
      // Phase 4 (#1173): the comprehensive per-setting projection block (all
      // other user-facing settings) for query-side holistic reconstruction.
      // #5582: plus the star card's saved state.
      config: SettingsProjection.snapshotConfig(s, list: cloudModelList())
        .merging([StarPartyLedger.snapshotKey: StarPartyLedger().snapshotValue]) { own, _ in own }
    )
  }
}
