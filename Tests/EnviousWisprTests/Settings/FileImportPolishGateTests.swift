import AppKit
import EnviousWisprCore
import EnviousWisprServices
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprLLM
@testable import EnviousWisprLocalPolish

/// #2772 finding 7a — the Polish step let a user press Continue with a cloud engine
/// selected and no key saved. The wizard moved on, the run started, and polish was skipped
/// in silence. Founder: "right now, I don't have an OpenAI key selected but it's acting
/// like it's working."
///
/// **Product coverage, not a drift guard.** What fails here is a person pressing a button
/// that promises cleanup and receiving none.
@Suite("Transcribe a File polish gate (#2772)", .tags(.productOutcome))
struct FileImportPolishGateTests {

  @Test("a reserved shared key change blocks import admission before its task starts")
  @MainActor
  func pendingSharedMutationBlocksAdmission() async throws {
    _ = NSApplication.shared
    let home = try SettingsMapRenderingTests.Home(provider: .openAI)
    let presence = SavedKeyPresence()
    presence.recordRead(.present, for: .openAI)
    let access = CredentialAccessLane()
    let discovery = LLMModelDiscoveryCoordinator(
      keychainManager: home.keys, cacheDefaults: home.defaults, savedKeyPresence: presence,
      credentialAccess: access, validationEmitter: { _, _, _, _, _ in },
      discoverModels: { _, _ in [] })
    let runtimes = LocalPolishRuntimeSet(egOne: home.egOne, s1Mini: home.s1)
    let availability = AIAvailabilityCoordinator(defaults: home.defaults)
    var writer = CredentialWriter(
      keychainManager: home.keys, presence: presence, discovery: discovery, access: access)
    writer.emit = { _, _, _ in }
    @MainActor
    func liveGate(_ provider: LLMProvider) -> FileImportPolishReadiness {
      FileImportPolishGate.readiness(
        provider: provider, savedKey: .present,
        hasUnsavedKeyDraft: false, importOllamaModel: "", llmDiscovery: discovery,
        localPolishRuntimes: runtimes, egOneSize: .full, aiAvailability: availability,
        setup: home.setup, savedKeyPresence: presence, chatGPTPlan: nil)
    }
    #expect(liveGate(.openAI) == .ready)
    let admission = writer.admit(.openAI, settings: home.settings, surface: .dictation)
    #expect(liveGate(.openAI) == .blocked(.checking))
    #expect(liveGate(.gemini) == .ready)
    _ = await writer.clear(.openAI, settings: home.settings, admission: admission)
    #expect(presence.state(for: .openAI) == .absent)
    #expect(presence.hasPendingMutation(for: .openAI) == false)
  }

  @Test("pending debug import key reads never enter blocking storage")
  @MainActor
  func pendingDebugReadSkipsStorage() {
    let storage = ThreadRecordingCredentialStore()
    let manager = KeychainManager(backend: .legacyFiles, legacyStore: storage)
    let presence = SavedKeyPresence()
    let pending = presence.beginMutation(for: .openAI)
    #expect(
      FileImportPolishGate.savedKey(for: .openAI, keychain: manager, presence: presence) == .unknown
    )
    #expect(storage.readEntries == 0)
    presence.endMutation(pending)
    #expect(
      FileImportPolishGate.savedKey(for: .openAI, keychain: manager, presence: presence) == .absent)
    #expect(storage.readEntries == 1)
  }

  /// Full installed, Mini and Micro not: each size's facts and the import gate answer for the
  /// size the person picked, never another's (#4473).
  @MainActor
  private static func sizedWorld() throws -> (
    home: SettingsMapRenderingTests.Home, runtimes: LocalPolishRuntimeSet
  ) {
    _ = NSApplication.shared
    let home = try SettingsMapRenderingTests.Home(provider: .egOne)
    let full = LocalPolishExactModelTests.runtime(.egOne(.full), defaults: home.defaults)
    let mini = LocalPolishExactModelTests.runtime(.egOne(.mini), defaults: home.defaults)
    let micro = LocalPolishExactModelTests.runtime(.egOne(.micro), defaults: home.defaults)
    full.applyInstallStateForTesting(.installed(version: "1.3"))
    mini.applyInstallStateForTesting(.notInstalled)
    micro.applyInstallStateForTesting(.paused)
    let s1 = LocalPolishExactModelTests.runtime(.s1Mini, defaults: home.defaults)
    return (home, LocalPolishRuntimeSet(egOne: full, s1Mini: s1, additional: [mini, micro]))
  }

  @MainActor
  private static func sizedFacts(
    _ world: (home: SettingsMapRenderingTests.Home, runtimes: LocalPolishRuntimeSet),
    size: EGOneSize
  ) -> PolishSetupFacts {
    PolishSetupFacts.live(
      localPolishRuntimes: world.runtimes, egOneSize: size,
      aiAvailability: AIAvailabilityCoordinator(defaults: world.home.defaults),
      setup: world.home.setup, validationProvider: nil, cloudValidation: .idle,
      openAIKeySaved: nil, geminiKeySaved: nil, claudeKeySaved: nil,
      savedKeyPresence: SavedKeyPresence(), cloudVerdicts: [:], ollamaModel: "",
      selectedCloudModel: nil, cloudModelEvidence: [:], chatGPTPlan: nil)
  }

  @Test("History offers every installed EG-1 size regardless of the default size")
  @MainActor
  func historyChoicesIncludeInstalledSizes() throws {
    let world = try Self.sizedWorld()
    let settings = world.home.settings
    settings.selectEGOneSize(.mini)
    world.runtimes.runtime(for: .egOne(.micro))?.applyInstallStateForTesting(
      .installed(version: "1.0"))
    let presence = SavedKeyPresence()
    let choices = HistoryPolishChoices(
      settings: settings, monitor: PolishSetupMonitorHolder(), runtime: world.runtimes,
      availability: AIAvailabilityCoordinator(defaults: world.home.defaults),
      setup: world.home.setup,
      discovery: LLMModelDiscoveryCoordinator(
        keychainManager: world.home.keys,
        cacheDefaults: world.home.defaults, savedKeyPresence: presence,
        discoverModels: { _, _ in [] }),
      savedKeys: presence,
      chatGPT: ChatGPTAccountStatus(settings: settings, fetchModels: { [] }),
      ollamaRemoteness: { _ in nil })
    for surface in [HistoryRepolishRunner.Surface.dictation, .transcript] {
      #expect(Set(choices.available(for: surface).compactMap(\.egOneSize)) == [.full, .micro])
    }
    #expect(choices.available(for: .summary).compactMap(\.egOneSize).isEmpty)
  }

  @Test("a saved Ollama embedder blocks Continue; unknown capability stays allowed (#2884)")
  @MainActor
  func savedEmbedderBlocksContinue() {
    let rows = OllamaSetupService.parseDownloadedModels(fromTagsModels: [
      ["name": "bge-m3:latest", "capabilities": ["embedding"]], ["name": "old:latest"],
    ])
    func gate(_ model: String) -> FileImportPolishReadiness {
      Self.readiness(provider: .ollama, ollamaModel: .from(model: model, models: rows))
    }
    #expect(gate("bge-m3") == .blocked(.needsSetup))
    #expect(gate("old") == .ready)
    #expect(ProviderSetupSection.ollamaStepIndex(.ready, models: rows) == 4)
    #expect(ProviderSetupSection.ollamaStepIndex(.ready, models: [rows[0]]) == 3)
  }

  @Test("History drops an embedder from its choices while the inventory keeps it (#2884)")
  @MainActor
  func historyOllamaGenerationChoices() {
    let models = OllamaSetupService.parseDownloadedModels(fromTagsModels: [
      ["name": "bge-m3:latest", "capabilities": ["embedding"]],
      ["name": "qwen3:8b", "capabilities": ["completion"]],
    ])
    #expect(models.map(\.exactName) == ["bge-m3:latest", "qwen3:8b"])
    #expect(HistoryPolishChoices.ollamaChoiceNames(from: models) == ["qwen3:8b"])
  }

  // A user who chose Mini would be told EG-1 is ready from the full size's files, then get no polish.
  @Test("setup facts read the chosen EG-1 size's own install state")
  @MainActor
  func factsReadThePreferredSize() throws {
    let world = try Self.sizedWorld()
    #expect(Self.sizedFacts(world, size: .full).egOneInstall == .installed(version: "1.3"))
    #expect(Self.sizedFacts(world, size: .mini).egOneInstall == .notInstalled)
    #expect(Self.sizedFacts(world, size: .micro).egOneInstall == .paused)
    #expect(
      PolishSetupReadiness.evaluate(provider: .egOne, facts: Self.sizedFacts(world, size: .full))
        == .noProblem)
    #expect(
      PolishSetupReadiness.evaluate(provider: .egOne, facts: Self.sizedFacts(world, size: .mini))
        == .problem(.localEngineNotDownloaded(.egOne)))
  }

  // A user who chose Mini would be allowed to import with no Mini on disk and get unpolished text.
  @Test("the import gate blocks on the chosen EG-1 size, not on another size that is installed")
  @MainActor
  func importGateFollowsTheChosenSize() throws {
    let world = try Self.sizedWorld()
    let presence = SavedKeyPresence()
    let discovery = LLMModelDiscoveryCoordinator(
      keychainManager: world.home.keys, cacheDefaults: world.home.defaults,
      savedKeyPresence: presence, discoverModels: { _, _ in [] })
    let availability = AIAvailabilityCoordinator(defaults: world.home.defaults)
    func gate(_ size: EGOneSize) -> FileImportPolishReadiness {
      FileImportPolishGate.readiness(
        provider: .egOne, savedKey: .absent, hasUnsavedKeyDraft: false, importOllamaModel: "",
        llmDiscovery: discovery, localPolishRuntimes: world.runtimes, egOneSize: size,
        aiAvailability: availability, setup: world.home.setup, savedKeyPresence: presence,
        chatGPTPlan: nil)
    }
    #expect(gate(.mini) == .blocked(.needsSetup))
    #expect(gate(.full) == .ready)
  }

  // #5394: a ChatGPT user without a key could not import, or a key this mode ignores let them.
  @Test("on ChatGPT plan the import gate asks for the sign-in, never for the API key")
  @MainActor
  func importGateFollowsTheChatGPTSession() throws {
    let world = try Self.sizedWorld()
    let presence = SavedKeyPresence()
    let discovery = LLMModelDiscoveryCoordinator(
      keychainManager: world.home.keys, cacheDefaults: world.home.defaults,
      savedKeyPresence: presence, discoverModels: { _, _ in [] })
    let availability = AIAvailabilityCoordinator(defaults: world.home.defaults)
    func gate(
      key: SavedKeyState, session: SavedKeyState, draft: Bool = false
    ) -> FileImportPolishReadiness {
      FileImportPolishGate.readiness(
        provider: .openAI, savedKey: key, hasUnsavedKeyDraft: draft, importOllamaModel: "",
        llmDiscovery: discovery, localPolishRuntimes: world.runtimes, egOneSize: .full,
        aiAvailability: availability, setup: world.home.setup, savedKeyPresence: presence,
        chatGPTPlan: ChatGPTPlanFact(session: session, signedOutByServer: false, revision: 1))
    }
    #expect(gate(key: .absent, session: .present) == .ready)
    #expect(gate(key: .absent, session: .present, draft: true) == .ready)
    #expect(gate(key: .present, session: .absent) == .blocked(.needsSetup))
  }

  // #5394: the file would come back without polish, and the person chose OpenAI for it.
  @Test("a file waits for the plan's model")
  func importWaitsForThePlanModel() {
    let ready = FileImportPolishReadiness.ready
    #expect(ready.requiring(.chosen) == .ready)
    #expect(ready.requiring(.asking) == .blocked(.checking))
    #expect(ready.requiring(.missing) == .blocked(.needsSetup))
    #expect(
      FileImportPolishReadiness.blocked(.availabilityUnconfirmed).requiring(.missing)
        == .blocked(.availabilityUnconfirmed))
  }

  /// Everything the gate reads, with the values that mean "healthy" so each test can name
  /// only the one fact it is about.
  private static func readiness(
    provider: LLMProvider,
    savedKey: SavedKeyState = .present,
    hasUnsavedKeyDraft: Bool = false,
    keyValidation: LLMModelDiscoveryCoordinator.KeyValidationState = .idle,
    egOneInstall: EGOneInstallState = .installed(version: "1.1"),
    egOneHealth: EGOneHealth = .green,
    s1MiniInstall: EGOneInstallState = .installed(version: "1.0"),
    s1MiniHealth: EGOneHealth = .green,
    appleStatus: AIAvailabilityStatus? = .available,
    ollamaSetup: OllamaSetupState = .ready,
    ollamaModelIsArmed: Bool = true,
    ollamaModel: OllamaModelFact? = nil
  ) -> FileImportPolishReadiness {
    FileImportPolishGate.readiness(
      provider: provider,
      facts: PolishSetupFacts(
        egOneInstall: egOneInstall, egOneHealth: egOneHealth,
        s1MiniInstall: s1MiniInstall, s1MiniHealth: s1MiniHealth,
        appleStatus: appleStatus, appleFailureReasons: [], appleIsChecking: false,
        // The verdict passed in is about the provider under test, as the live composer
        // arranges it.
        validationProvider: provider, cloudValidation: keyValidation, credentialRevisions: [:],
        cloudVerdicts: [:],
        openAIKeySaved: savedKey.asSavedFlag, geminiKeySaved: savedKey.asSavedFlag,
        claudeKeySaved: savedKey.asSavedFlag,
        ollamaSetup: ollamaSetup,
        ollamaModel: ollamaModel ?? (ollamaModelIsArmed ? .installed : .notInstalled)),
      hasUnsavedKeyDraft: hasUnsavedKeyDraft)
  }

  /// The finding itself, on all three cloud engines rather than the one the founder had
  /// selected.
  @Test("a cloud engine with no saved key blocks Continue")
  func cloudWithNoKeyBlocks() {
    for provider in [LLMProvider.openAI, .gemini, .claude] {
      let verdict = Self.readiness(provider: provider, savedKey: .absent)
      #expect(
        verdict == .blocked(.needsSetup),
        "\(provider) with no key returned \(verdict)")
      #expect(verdict.footer == "Finish setting this one up, or pick another.")
    }
  }

  /// The other direction, so a gate that blocked everything would fail too.
  @Test("a cloud engine with a saved key is allowed through unvalidated")
  func cloudWithASavedKeyProceeds() {
    for provider in [LLMProvider.openAI, .gemini, .claude] {
      #expect(Self.readiness(provider: provider, savedKey: .present).isReady)
    }
  }

  /// Plan §7: a Keychain we could not read must never be reported as "you have no key".
  /// The distinction is the whole reason the saved-key state has three values.
  @Test("an unreadable Keychain says so, and does not accuse the user of having no key")
  func unreadableKeychainIsItsOwnAnswer() {
    let verdict = Self.readiness(provider: .openAI, savedKey: .unknown)
    #expect(verdict == .blocked(.couldNotCheckKey))
    #expect(verdict.footer == "We could not check your saved key. Try again, or pick another.")
  }

  /// Plan §7 asks readiness to tell five states apart, and this is the one that reads as
  /// "you did nothing" while the user did almost everything. Polish reads the Keychain and
  /// not the field, so an unsaved draft runs as no key at all.
  @Test("a typed but unsaved key says so, rather than 'finish setting this up'")
  func anUnsavedDraftIsItsOwnAnswer() {
    let verdict = Self.readiness(
      provider: .claude, savedKey: .absent, hasUnsavedKeyDraft: true)
    #expect(verdict == .blocked(.unsavedKey))
    #expect(verdict.footer == "Press Save to finish, or pick another.")
    #expect(
      FileImportPolishSubtitle.text(provider: .claude, readiness: verdict) == "Key not saved")
    // And the other side of the same fork, so one arm cannot swallow the other.
    #expect(
      Self.readiness(provider: .claude, savedKey: .absent, hasUnsavedKeyDraft: false)
        == .blocked(.needsSetup))
  }

  /// The replacement-key case, which is the same fact as the row above wearing a saved key.
  /// It reads worse than a missing key: the run does not stop, it proceeds under the OLD
  /// value while the user believes they changed it. Found by the cloud review of PR #2786.
  @Test("a replacement key typed over a saved one blocks until it is saved")
  func aReplacementKeyBlocksUntilSaved() {
    let verdict = Self.readiness(
      provider: .openAI, savedKey: .present, hasUnsavedKeyDraft: true)
    #expect(verdict == .blocked(.unsavedKey))
    #expect(
      FileImportPolishSubtitle.text(provider: .openAI, readiness: verdict) == "Key not saved")
    // Both other sides, so no arm can swallow another: a saved key nobody has retyped is
    // ready, and the block outranks a stale invalid verdict about the key being replaced.
    #expect(
      Self.readiness(provider: .openAI, savedKey: .present, hasUnsavedKeyDraft: false)
        == .ready)
    #expect(
      Self.readiness(
        provider: .openAI, savedKey: .present, hasUnsavedKeyDraft: true,
        keyValidation: .invalid("nope")) == .blocked(.unsavedKey))
  }

  /// Named for what the state IS, not for one cause of it. `KeyValidationState.invalid`
  /// also carries general discovery and network failures, so "the provider refused the key"
  /// would be a claim this row cannot make. Narrowed by Codex.
  @Test("a failed key check blocks, even though a key is stored")
  func aFailedKeyCheckBlocks() {
    #expect(
      Self.readiness(
        provider: .openAI, savedKey: .present, keyValidation: .invalid("Invalid API key"))
        == .blocked(.needsSetup))
  }

  @Test("a validation in flight asks the user to wait, not to act")
  func validationInFlightIsChecking() {
    #expect(
      Self.readiness(provider: .openAI, savedKey: .absent, keyValidation: .validating)
        == .blocked(.checking))
  }

  /// Finding 7f/7h. Ollama is a separate app, and every one of these is a trip into it.
  @Test("Ollama blocks until it is installed, running, and has a model armed")
  func ollamaBlocksUntilItCanRun() {
    let blocking: [OllamaSetupState] = [
      .notInstalled, .installedNotRunning, .runningNoModels, .error("boom"),
    ]
    for state in blocking {
      #expect(
        Self.readiness(provider: .ollama, ollamaSetup: state) == .blocked(.needsSetup),
        "Ollama in \(state) did not block")
    }
    #expect(
      Self.readiness(provider: .ollama, ollamaSetup: .ready, ollamaModelIsArmed: false)
        == .blocked(.needsSetup),
      "Ollama running with nothing armed did not block")
    #expect(Self.readiness(provider: .ollama, ollamaSetup: .ready).isReady)
  }

  /// A bundled engine that is downloading clears itself, so the user is asked to wait. One
  /// that is not installed at all, or is refusing to start, is their move.
  @Test("a bundled engine tells the user to wait or to act, and never confuses the two")
  func bundledEngineSeparatesWaitingFromActing() {
    for provider in [LLMProvider.egOne, .s1Mini] {
      let installing = Self.readiness(
        provider: provider,
        egOneInstall: .downloading(fractionCompleted: 0.4, upgrade: nil),
        s1MiniInstall: .downloading(fractionCompleted: 0.4, upgrade: nil))
      #expect(installing == .blocked(.checking), "\(provider) mid-download said \(installing)")

      let missing = Self.readiness(
        provider: provider, egOneInstall: .notInstalled, s1MiniInstall: .notInstalled)
      #expect(missing == .blocked(.needsSetup), "\(provider) not installed said \(missing)")

      // **An INSTALLED bundled engine is admitted whatever its server is doing**, and Live
      // UAT on 2026-09-10 is why. There is one local inference slot; selecting EG-1 for an
      // import starts its server and dictation's reconciler takes the slot back, because
      // outside a run nothing pins the import's choice. Requiring green health blocked
      // Continue forever for anyone whose two polishers differ. The RUN starts and awaits
      // the server (chunk 2) and defers that reconciliation while it holds the claim.
      for health in [EGOneHealth.green, .yellow(reason: "starting"), .red(reason: "dead")] {
        let verdict = Self.readiness(
          provider: provider, egOneHealth: health, s1MiniHealth: health)
        #expect(
          verdict.isReady,
          "\(provider) installed but blocked on health \(health): \(verdict)")
      }

      #expect(Self.readiness(provider: provider).isReady)
    }
  }

  /// Apple Intelligence blocks WITHOUT diagnosing. An overall availability status does not
  /// establish that the Mac cannot run it, and the editor below the cards already shows the
  /// report's own per-gate explanation and a re-check. A first version said "cannot run on
  /// this Mac" for a degraded or unknown reading, which is a claim the input cannot support.
  /// Found by Codex.
  @Test("an unconfirmed Apple Intelligence status blocks without diagnosing the Mac")
  func appleIntelligenceBlocksWithoutDiagnosing() {
    for status in [AIAvailabilityStatus.unavailable, .degraded, .unknown] {
      let verdict = Self.readiness(provider: .appleIntelligence, appleStatus: status)
      #expect(verdict == .blocked(.availabilityUnconfirmed), "\(status) said \(verdict)")
      #expect(
        verdict.footer == "That engine is not ready. Check its status below, or pick another.")
      #expect(!verdict.footer!.contains("cannot run on this Mac"))
    }
    #expect(
      Self.readiness(provider: .appleIntelligence, appleStatus: nil) == .blocked(.checking),
      "an availability check that has not answered yet is not a verdict")
    #expect(Self.readiness(provider: .appleIntelligence).isReady)
  }

  /// Polish deliberately off for imports. Numbers, dates, saved words and filler removal
  /// still run, so there is nothing to set up and nothing to block.
  @Test("no cleanup chosen is not a blocked state")
  func noCleanupIsReady() {
    #expect(Self.readiness(provider: .none).isReady)
    #expect(Self.readiness(provider: .none).footer == nil)
  }

  /// Finding 7g: the subtitle is computed FROM the verdict, so the two cannot disagree.
  /// This is the property the founder named as "the free tell for 7a".
  @Test("no card says a cloud engine is ready while the gate is blocking it")
  func theSubtitleAgreesWithTheGate() {
    for provider in LLMProvider.allCases {
      for savedKey in [SavedKeyState.present, .absent, .unknown] {
        for ollama in [OllamaSetupState.ready, .notInstalled] {
          let verdict = Self.readiness(
            provider: provider, savedKey: savedKey, ollamaSetup: ollama)
          let subtitle = FileImportPolishSubtitle.text(provider: provider, readiness: verdict)
          #expect(!subtitle.isEmpty, "\(provider) has no subtitle")
          if !verdict.isReady {
            #expect(
              subtitle != "Cloud based" && subtitle != "On device" && subtitle != "Ready",
              "\(provider) reads \"\(subtitle)\" while the gate blocks with \(verdict)")
          }
        }
      }
    }
  }

  // #5394: "Needs a key" would send a person with a ChatGPT plan to buy an API key.
  @Test("OpenAI on a ChatGPT plan never asks for a key")
  func chatGPTPlanNeedsNoKey() {
    func line(_ provider: LLMProvider, plan: Bool) -> String {
      FileImportPolishSubtitle.text(
        provider: provider, readiness: .blocked(.needsSetup), onChatGPTPlan: plan)
    }
    #expect(line(.openAI, plan: true) == "Needs setup")
    #expect(line(.openAI, plan: false) == "Needs a key")
    #expect(line(.claude, plan: true) == "Needs a key")
  }

  /// **A readiness word must never become a LOCATION claim.** A first version returned
  /// "On this Mac" for a ready Ollama, on a screen where the user approves sending their
  /// transcript — and the daemon proxies some models to Ollama's own servers, so that
  /// sentence is false for exactly the models it matters for. Readiness does not know which
  /// model is selected; `TranscribeFileView.polisherLocation` does. Found by Codex.
  @Test("no Ollama subtitle claims the text stays on this Mac")
  func theOllamaSubtitleMakesNoLocalityClaim() {
    for readiness in [
      FileImportPolishReadiness.ready, .blocked(.needsSetup), .blocked(.checking),
      .blocked(.availabilityUnconfirmed), .blocked(.couldNotCheckKey), .blocked(.unsavedKey),
    ] {
      let subtitle = FileImportPolishSubtitle.text(provider: .ollama, readiness: readiness)
      #expect(
        !subtitle.lowercased().contains("this mac"),
        "the Ollama card says \"\(subtitle)\" from readiness alone")
    }
  }

  /// House rule: no em or en dash in any user-facing string.
  @Test("no footer or subtitle carries an em or en dash")
  func noDashes() {
    var strings: [String] = []
    for block in [
      FileImportPolishBlock.needsSetup, .checking, .availabilityUnconfirmed,
      .couldNotCheckKey, .unsavedKey,
    ] {
      strings.append(block.footer)
      for provider in LLMProvider.allCases {
        strings.append(
          FileImportPolishSubtitle.text(provider: provider, readiness: .blocked(block)))
      }
    }
    for provider in LLMProvider.allCases {
      strings.append(FileImportPolishSubtitle.text(provider: provider, readiness: .ready))
    }
    for line in strings {
      #expect(!line.contains("\u{2014}") && !line.contains("\u{2013}"), "dash in \"\(line)\"")
    }
  }

  /// The other shared resource on the page (#2772). Leaving Ollama on one surface used to
  /// cancel the download, the resolving name and the warm-up for both, so choosing a
  /// different file polisher threw away gigabytes dictation was still waiting on. Found by
  /// the cloud review of PR #2786.
  ///
  /// All four cells, because the fix is a two-way condition and either half alone would pass
  /// a version that never cancels.
  @Test("leaving Ollama on one surface keeps the shared download while the other still uses it")
  func sharedOllamaWorkOutlivesAnImportOnlySwitch() {
    // Import leaves; dictation stays on Ollama: keep.
    #expect(
      !SharedOllamaCleanup.mayCancel(
        leaving: .fileImport, dictation: .ollama, importEffective: .appleIntelligence,
        summary: .none))
    // Import leaves; dictation never used Ollama: cancel.
    #expect(
      SharedOllamaCleanup.mayCancel(
        leaving: .fileImport, dictation: .claude, importEffective: .appleIntelligence,
        summary: .none))
    // Dictation leaves; import overrides to Ollama on its own: keep.
    #expect(
      !SharedOllamaCleanup.mayCancel(
        leaving: .dictation, dictation: .claude, importEffective: .ollama, summary: .none))
    // Dictation leaves and import follows it, so its effective provider left too: cancel.
    #expect(
      SharedOllamaCleanup.mayCancel(
        leaving: .dictation, dictation: .claude, importEffective: .claude, summary: .none))
  }

  /// The armed Ollama model must be one the daemon has (#2772). `.ready` only says some
  /// model is installed; a name removed outside the app stayed armed and the run produced
  /// raw output from every part. Found by the cloud review of PR #2786.
  @Test("an Ollama model is armed only when the daemon's list has it, matched canonically")
  func anArmedOllamaModelMustBeDownloaded() {
    let rows = OllamaSetupService.parseDownloadedModels(fromTagsModels: [
      ["name": "llama3:latest"], ["name": "mistral:7b"],
    ])
    #expect(OllamaModelFact.from(model: "llama3", models: rows) == .installed)
    #expect(OllamaModelFact.from(model: "llama3:latest", models: rows) == .installed)
    #expect(OllamaModelFact.from(model: "mistral:7b", models: rows) == .installed)
    #expect(OllamaModelFact.from(model: "mistral", models: rows) == .notInstalled)
    #expect(OllamaModelFact.from(model: "gemma", models: rows) == .notInstalled)
    #expect(OllamaModelFact.from(model: "", models: rows) == .notChosen)
    // And the gate itself: a ready daemon with the model gone is "needs setup", not ready.
    #expect(
      Self.readiness(provider: .ollama, ollamaSetup: .ready, ollamaModelIsArmed: false)
        == .blocked(.needsSetup))
    #expect(
      Self.readiness(provider: .ollama, ollamaSetup: .ready, ollamaModelIsArmed: true) == .ready)
  }

  /// "Edited" means the screen and the store disagree, and nothing else (#2772). A flag set
  /// by typing stayed true after the user typed and then put the saved key back exactly, and
  /// the gate blocked a key that was saved and correct. Found by the cloud review of
  /// PR #2786.
  @Test("a key typed and then restored to the saved value is not edited")
  @MainActor
  func aRestoredKeyIsNotEdited() {
    let model = ProviderSetupModel()
    model.openAIKey = "sk-saved"
    model.openAIKeyPersistedDigest = ProviderSetupModel.digest("sk-saved")
    #expect(!model.openAIKeyEdited)
    model.openAIKey = "sk-replacement"
    #expect(model.openAIKeyEdited)
    model.openAIKey = "sk-saved"
    #expect(!model.openAIKeyEdited, "the store and the screen agree again")
    // A fresh model with nothing persisted: empty is not edited, typing is.
    let fresh = ProviderSetupModel()
    #expect(!fresh.geminiKeyEdited)
    fresh.geminiKey = "AIza"
    #expect(fresh.geminiKeyEdited)
  }

  /// The shared editor's "which run will use this change" sentences name the host's run
  /// (#2772). On the import page they said "recording" and "dictation" for changes that
  /// reach the next file. Found by the cloud review of PR #2786.
  @Test("frozen-setting copy names the file on the import page and the recording on dictation")
  func frozenCopyNamesTheHostsRun() {
    #expect(SettingsCopy.frozenPerImport.contains("next file"))
    #expect(!SettingsCopy.frozenPerImport.contains("recording"))
    #expect(SettingsCopy.frozenPerRecording.contains("next recording"))
    #expect(S1ControlCopy.fileImportIntro.contains("next file"))
    #expect(S1ControlCopy.fileImportIntro.contains("shared with dictation"))
  }
}
