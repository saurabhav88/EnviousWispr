#if DEBUG
  import AppKit
  import EnviousWisprASR
  import EnviousWisprCore
  import EnviousWisprLLM
  import EnviousWisprLocalPolish
  import EnviousWisprModelDelivery
  import EnviousWisprPipeline
  import EnviousWisprPostProcessing
  import EnviousWisprServices
  import Foundation

  /// #3765: turns one dev-control request into one call on the owner the UI uses.
  ///
  /// The door hands it an admitted command and its arguments; it returns a result payload
  /// or an error code. Only allowlisted command names exist, so the door can log the
  /// command without logging anything the client wrote. Error codes are a closed set
  /// (`ErrorCode`), so a log line never carries owner text.
  @MainActor
  final class DevControlDispatcher {
    enum Command: String, CaseIterable {
      case ping
      case settingsList = "settings.list"
      case settingsGet = "settings.get"
      case settingsSet = "settings.set"
      case languageSet = "language.set"
      case channelSet = "channel.set"
      case shortcutSet = "shortcut.set"
      case shortcutClear = "shortcut.clear"
      case keysSet = "keys.set"
      case keysClear = "keys.clear"
      /// #5394: the ChatGPT account: state names and counts only, never a token, email or id.
      case chatGPTStatus = "chatgpt.status"
      case chatGPTSignIn = "chatgpt.signIn"
      case chatGPTSignOut = "chatgpt.signOut"
      case chatGPTExpire = "chatgpt.expire"
      case status
      case historyList = "history.list"
      case historyGet = "history.get"
      /// #4798: deletes ONE dictation or import row through History's own Delete.
      case historyDelete = "history.delete"
      case wordsList = "words.list"
      case wordsAdd = "words.add"
      case wordsUpdate = "words.update"
      case wordsRemove = "words.remove"
      case modelsParakeetDownload = "models.parakeet.download"
      case modelsParakeetCancel = "models.parakeet.cancel"
      case modelsWhisperDownload = "models.whisper.download"
      case modelsWhisperCancel = "models.whisper.cancel"
      case modelsEGOneDownload = "models.egone.download"
      case modelsEGOneCancel = "models.egone.cancel"
      case modelsEGOneRemove = "models.egone.remove"
      /// #4528 C2c.2a (plan M22): S1-mini's Download/Resume and Cancel on its own runtime.
      case modelsS1MiniDownload = "models.s1mini.download"
      case modelsS1MiniCancel = "models.s1mini.cancel"
      /// #4443: EG-M meeting summary model download, cancel, remove, and status.
      case modelsEGMDownload = "models.egm.download"
      case modelsEGMCancel = "models.egm.cancel"
      case modelsEGMRemove = "models.egm.remove"
      case modelsEGMStatus = "models.egm.status"
      /// #5414: the two Cohere speech models, one segment per size.
      case modelsCohereLargeDownload = "models.cohere-large.download"
      case modelsCohereLargeUse = "models.cohere-large.use"
      case modelsCohereLargeCancel = "models.cohere-large.cancel"
      case modelsCohereLargeRemove = "models.cohere-large.remove"
      case modelsCohereLargeStatus = "models.cohere-large.status"
      case modelsCohereSmallDownload = "models.cohere-small.download"
      case modelsCohereSmallUse = "models.cohere-small.use"
      case modelsCohereSmallCancel = "models.cohere-small.cancel"
      case modelsCohereSmallRemove = "models.cohere-small.remove"
      case modelsCohereSmallStatus = "models.cohere-small.status"
      /// #4528 C2c.2a (plan §3.9): the new Setup's DEBUG backend session. `status` reads only.
      case onboardingStatus = "onboarding.status"
      case onboardingBegin = "onboarding.begin"
      case onboardingReset = "onboarding.reset"
      case onboardingGoto = "onboarding.goto"
      case onboardingSend = "onboarding.send"
      case onboardingStop = "onboarding.stop"
      /// #4528 C2c.2b: DEBUG simulation (advice profile, M5 permissions, approved faults).
      case onboardingProfile = "onboarding.profile"
      case onboardingPermissions = "onboarding.permissions"
      case onboardingFault = "onboarding.fault"
      case onboardingPresent = "onboarding.present"
      case onboardingRetryWarmup = "onboarding.retry-warmup"
      case onboardingRetryPolish = "onboarding.retry-polish"
      /// #5456 Live UAT: one bounded main-thread stall (DEBUG only, like this whole door).
      case onboardingStallMain = "onboarding.stall-main"
      case dictationStart = "dictation.start"
      case dictationStop = "dictation.stop"
      case dictationCancel = "dictation.cancel"
      case dictationReceipt = "dictation.receipt"
      case meetingStart = "meeting.start"
      case meetingImport = "meeting.import"
      case meetingImportStatus = "meeting.importStatus"
      case meetingStop = "meeting.stop"
      case meetingStatus = "meeting.status"
      case meetingList = "meeting.list"
      case meetingGet = "meeting.get"
      case meetingRetry = "meeting.retry"
      case meetingDeleteAudio = "meeting.deleteAudio"
      case meetingDelete = "meeting.delete"
      case meetingNotesGet = "meeting.notes.get"
      case meetingNotesSet = "meeting.notes.set"
      case meetingSummaryGet = "meeting.summary.get"
      case meetingSummaryWrite = "meeting.summary.write"
      case meetingLive = "meeting.live"
      /// #4105: the live words choice a meeting would use now (read only).
      case meetingLiveWordsStatus = "meeting.liveWordsStatus"
      /// #4319: EG-1's bundled server slots, content-free (read only).
      case meetingEgOneSlots = "meeting.egOneSlots"
      /// #5652: notes apps, through the owners the page and the settings tab use.
      case meetingNoteAppsGet = "meeting.noteApps.get"
      case meetingNoteAppsSet = "meeting.noteApps.set"
      case meetingNoteAppsPlaces = "meeting.noteApps.places"
      case meetingSend = "meeting.send"
      case meetingSentGet = "meeting.sent.get"
      case meetingSentAct = "meeting.sent.act"
      case callSimulate = "call.simulate"
      /// The features that are not plain settings (`DevControlFeatures`).
      case snippetsList = "snippets.list"
      case snippetsAdd = "snippets.add"
      case snippetsUpdate = "snippets.update"
      case snippetsRemove = "snippets.remove"
      case snippetsKeyword = "snippets.keyword"
      case packsList = "packs.list"
      case packsSet = "packs.set"
      case updatesStatus = "updates.status"
      case updatesSet = "updates.set"
      case pillsList = "pills.list"
      case pillsShow = "pills.show"
      case pillsStatus = "pills.status"
      case pillsDismiss = "pills.dismiss"
      case bluetoothStatus = "bluetooth.status"
      case bluetoothSet = "bluetooth.set"
    }

    enum ErrorCode: String, CaseIterable {
      case unknownCommand
      case unknownKey
      case badArgs
      case badValue
      case checkFailed
      case catalogUnavailable
      case notFound
      /// The word owner refused the change; the reply carries its own message.
      case rejected
      /// Another dictation command is running, or the engine is not at rest.
      case busy
      case doorClosed
      case frontAppNotRunning
      case frontAppAmbiguous
      case frontAppNotFront
      /// The front app changed after a take started; its cancellation was requested and
      /// the reply carries the take's receipt.
      case frontAppLost
      /// The start path warmed or refused without minting a take.
      case notStarted
      case notRecording
      case superseded
      case wrongLaunch
      case unknownReceipt
      case receiptExpired
      /// The key store refused the save or clear; what is stored is now unknown.
      case storeFailed
      /// An owner the command needs was never handed to the door (a wiring fault).
      case notWired
      /// The answer would be larger than one reply may carry; the reply says how to page it.
      case tooLarge
    }

    enum Result {
      /// `forced` is true only for a settings write that skipped the screens' checks; the
      /// door puts it in the request's log line.
      case ok([String: Any], forced: Bool = false)
      case error(code: String, message: String)
      /// A refusal that still names a take the caller must inspect (`frontAppLost`).
      case errorWithReceipt(code: String, message: String, receipt: [String: Any])

      static func failure(_ code: ErrorCode, _ message: String) -> Result {
        .error(code: code.rawValue, message: message)
      }
    }

    /// The owners `status` reads, one closure each, so the bootstrapper can hand over the
    /// live objects and tests can hand over plain values. Every one is required: a missing
    /// owner is a wiring fault, never a default answer.
    struct StatusSources {
      /// `EngineCoordinator.status`: one snapshot per request, so selected, active and the
      /// switch fields never come from two different moments.
      let engineStatus: @MainActor () -> EngineStatus
      /// `EngineCoordinator.isSwitching`.
      let isSwitching: @MainActor () -> Bool
      /// The pipeline state of the dictation driver for one engine (the Parakeet kernel
      /// driver or the Whisper one). Asked only for `engineStatus().active`.
      let driverState: @MainActor (ASRBackendType) -> PipelineState
      /// `ModelDeliveryHome.parakeetState`.
      let parakeetDelivery: @MainActor () -> DeliveryState
      /// `WhisperSetupService.setupState`.
      let whisperSetup: @MainActor () -> WhisperSetupState
      /// `FileImportCoordinator.isRunning`.
      let isFileImportRunning: @MainActor () -> Bool
      /// `SavedKeyPresence.state(for:)`: what a path already learned, never a fresh read.
      let savedKeyState: @MainActor (LLMProvider) -> SavedKeyState
    }

    /// History's rows as the History screen offers them (`TranscriptCoordinator
    /// .visibleTranscripts`): expired pending rows already left out, newest first, and no
    /// kind filter or search applied.
    struct HistorySource {
      let visibleTranscripts: @MainActor () async throws -> [Transcript]
      let savedRow: (@MainActor (UUID) async throws -> Transcript?)?
      /// #4798: History's own Delete of one row (`TranscriptCoordinator.deleteHistoryItem`,
      /// text and recordings), the call the History card makes. Nil when not wired.
      let delete: (@MainActor (UUID) async -> HistoryDeleteOutcome)?

      init(
        visibleTranscripts: @escaping @MainActor () async throws -> [Transcript],
        savedRow: (@MainActor (UUID) async throws -> Transcript?)? = nil,
        delete: (@MainActor (UUID) async -> HistoryDeleteOutcome)? = nil
      ) {
        self.visibleTranscripts = visibleTranscripts
        self.savedRow = savedRow
        self.delete = delete
      }
    }

    /// The Settings rows' model buttons, one closure each: Parakeet's foreground Resume and
    /// Cancel (`ModelDeliveryHome.resumeParakeetDownload()` / `cancelParakeetDownload()`;
    /// the row's background-upgrade and retry routes are not offered here) and
    /// Whisper's Download and Cancel (`WhisperSetupService.downloadModel()` /
    /// `cancelDownload()`). Each owner keeps its own guards and schedules its own work, so
    /// a call returning means the button was pressed, never that a download finished or a
    /// cancel drained.
    struct ModelActions {
      let parakeetDownload: @MainActor () -> Void
      let parakeetCancel: @MainActor () -> Void
      let whisperDownload: @MainActor () -> Void
      let whisperCancel: @MainActor () -> Void
      /// #4473: one EG-1 size's Download (or Resume) and Cancel, the same per-size actions
      /// the size cards press (`EGOneSizeActions`), and that size's install state (nil when
      /// the build has no runtime for the size).
      let egOneDownload: @MainActor (EGOneSize) -> Void
      let egOneCancel: @MainActor (EGOneSize) -> Void
      /// The size card's Remove, with its preference rule (plan #4473 §3.1.1 S9).
      let egOneRemove: @MainActor (EGOneSize) -> Void
      let egOneState: @MainActor (EGOneSize) -> EGOneInstallState?
      /// #4528 C2c.2a: S1-mini's runtime (nil when the build has none). Download returns
      /// whether the runtime accepted the start (`acceptsDownloadStart`), so a refusal is reported.
      var s1MiniDownload: (@MainActor () -> Bool)? = nil
      var s1MiniCancel: (@MainActor () -> Void)? = nil
      var s1MiniState: (@MainActor () -> EGOneInstallState?)? = nil
      var egmDownload: (@MainActor () -> Bool)? = nil
      var egmCancel: (@MainActor () -> Void)? = nil
      var egmRemove: (@MainActor () -> Void)? = nil
      var egmState: (@MainActor () -> DeliveryState?)? = nil
      /// #5414: one Cohere model's Download (returns whether the owner accepted the start),
      /// Cancel, Remove (returns whether the owner accepted the removal) and state. The defaults
      /// answer unavailable until the app wires the model library, so an unwired build refuses
      /// instead of pretending.
      var cohereDownload: @MainActor (SpeechModelID) -> Bool = { _ in false }
      /// Download & use: hold the pick, download, switch, save after the first good load.
      var cohereUse: @MainActor (SpeechModelID) -> Void = { _ in }
      var cohereCancel: @MainActor (SpeechModelID) -> Void = { _ in }
      var cohereRemove: @MainActor (SpeechModelID) -> Bool = { _ in false }
      var cohereState: @MainActor (SpeechModelID) -> [String: Any]? = { _ in nil }
    }

    /// Rows `history.list` returns when the request names no limit.
    static let defaultHistoryLimit = 20
    /// The most rows one `history.list` may ask for.
    static let maxHistoryLimit = 200

    private let settings: SettingsManager
    private let writeContext: DevControlSettings.WriteContext
    private let statusSources: StatusSources
    private let history: HistorySource
    private let models: ModelActions
    /// The writer the AI Polish screen's Save and Clear use; every key command goes through it.
    private let credentials: CredentialWriter
    /// The sign-in the AI Polish screen uses (#5394); nil when not wired.
    private let chatGPT: ChatGPTSignInCoordinator?
    /// Dictation commands and their receipts. Its launch id is the door's.
    let dictation: DevControlDictation
    var launchID: UUID { dictation.launchID }
    /// The same coordinator Your Words calls; every word command goes through it.
    private let words: CustomWordsCoordinator
    /// EnviousMeet commands, through the owners the page and the menu use (#3972 C6a).
    private let meetings: DevControlMeetings
    /// Call detection's simulation (#4012).
    private let calls: DevControlCalls
    /// The new Setup's DEBUG backend session (#4528 C2c.2a); nil when not wired.
    private let onboarding: DevControlOnboarding?
    /// Snippets, packs, updates, sample pills and Fast Bluetooth Mode; nil when not wired.
    private let features: DevControlFeatures?

    init(
      settings: SettingsManager, writeContext: DevControlSettings.WriteContext,
      status: StatusSources, history: HistorySource, models: ModelActions,
      dictation: DevControlDictation, credentials: CredentialWriter,
      chatGPT: ChatGPTSignInCoordinator? = nil,
      words: CustomWordsCoordinator, meetings: DevControlMeetings,
      calls: DevControlCalls = .unwired(), onboarding: DevControlOnboarding? = nil,
      features: DevControlFeatures? = nil
    ) {
      self.features = features
      self.onboarding = onboarding
      self.meetings = meetings
      self.calls = calls
      self.dictation = dictation
      self.credentials = credentials
      self.chatGPT = chatGPT
      self.settings = settings
      self.writeContext = writeContext
      self.statusSources = status
      self.history = history
      self.models = models
      self.words = words
    }

    func handle(_ command: Command?, args: [String: Any]) async -> Result {
      guard let command else {
        return .failure(.unknownCommand, "no such command")
      }
      switch command {
      case .ping:
        return .ok(["pong": true])
      case .settingsList:
        return .ok(["settings": DevControlSettings.catalog(settings)])
      case .settingsGet:
        switch key(in: args) {
        case .failure(let result): return result
        case .success(let key): return .ok(row(key))
        }
      case .settingsSet:
        return set(args)
      case .languageSet:
        return setLanguage(args)
      case .channelSet:
        return setChannel(args)
      case .shortcutSet:
        return setShortcut(args)
      case .shortcutClear:
        return clearShortcut(args)
      case .keysSet:
        return await setKey(args)
      case .keysClear:
        return await clearKey(args)
      case .chatGPTStatus:
        return await chatGPTReply()
      case .chatGPTSignIn:
        // The person approves in their browser; `chatgpt.status` says when it is done.
        chatGPT?.start(.signIn)
        return await chatGPTReply()
      case .chatGPTSignOut:
        if let chatGPT, await chatGPT.signOut() == false {
          return .failure(.busy, "ChatGPT sign-in is finishing")
        }
        return await chatGPTReply()
      case .chatGPTExpire:
        await ChatGPTSessionStore.shared.expireAccessTokenForTesting()
        return await chatGPTReply()
      case .status:
        return .ok(status())
      case .historyList:
        return await historyList(args)
      case .historyGet:
        return await historyGet(args)
      case .historyDelete:
        return await historyDelete(args)
      case .wordsList:
        return wordsList(args)
      case .wordsAdd:
        return await wordsAdd(args)
      case .wordsUpdate:
        return await wordsUpdate(args)
      case .wordsRemove:
        return await wordsRemove(args)
      case .modelsParakeetDownload:
        return model(.parakeet, "download", args, models.parakeetDownload)
      case .modelsParakeetCancel:
        return model(.parakeet, "cancel", args, models.parakeetCancel)
      case .modelsWhisperDownload:
        return model(.whisper, "download", args, models.whisperDownload)
      case .modelsWhisperCancel:
        return model(.whisper, "cancel", args, models.whisperCancel)
      case .modelsEGOneDownload:
        return egOneModel("download", args, models.egOneDownload)
      case .modelsEGOneCancel:
        return egOneModel("cancel", args, models.egOneCancel)
      case .modelsEGOneRemove:
        return egOneModel("remove", args, models.egOneRemove)
      case .modelsS1MiniDownload:
        return s1MiniModel("download", args)
      case .modelsS1MiniCancel:
        return s1MiniModel("cancel", args)
      case .modelsEGMDownload:
        return egmModel("download", args)
      case .modelsEGMCancel:
        return egmModel("cancel", args)
      case .modelsEGMRemove:
        return egmModel("remove", args)
      case .modelsEGMStatus:
        return egmModel("status", args)
      case .modelsCohereLargeDownload:
        return cohereModel(.cohereLarge, "download", args)
      case .modelsCohereLargeUse:
        return cohereModel(.cohereLarge, "use", args)
      case .modelsCohereLargeCancel:
        return cohereModel(.cohereLarge, "cancel", args)
      case .modelsCohereLargeRemove:
        return cohereModel(.cohereLarge, "remove", args)
      case .modelsCohereLargeStatus:
        return cohereModel(.cohereLarge, "status", args)
      case .modelsCohereSmallDownload:
        return cohereModel(.cohereSmall, "download", args)
      case .modelsCohereSmallUse:
        return cohereModel(.cohereSmall, "use", args)
      case .modelsCohereSmallCancel:
        return cohereModel(.cohereSmall, "cancel", args)
      case .modelsCohereSmallRemove:
        return cohereModel(.cohereSmall, "remove", args)
      case .modelsCohereSmallStatus:
        return cohereModel(.cohereSmall, "status", args)
      case .onboardingStatus:
        return onboardingCommand(args, allowed: []) { $0.status() }
      case .onboardingBegin:
        return onboardingCommand(args, allowed: []) { $0.begin() }
      case .onboardingReset:
        return onboardingCommand(args, allowed: []) { $0.reset() }
      case .onboardingStop:
        return onboardingCommand(args, allowed: []) { $0.stop() }
      case .onboardingProfile:
        return onboardingCommand(args, allowed: ["ram", "os", "afm", "lang", "clear"]) {
          $0.profile(args)
        }
      case .onboardingPermissions:
        return onboardingCommand(args, allowed: ["mic", "ax", "clear"]) {
          $0.permissionsCommand(args)
        }
      case .onboardingFault:
        return onboardingCommand(args, allowed: ["name", "off", "clear"]) { $0.fault(args) }
      case .onboardingPresent:
        return onboardingCommand(args, allowed: []) { $0.present() }
      case .onboardingRetryWarmup:
        return onboardingCommand(args, allowed: []) { $0.retryWarmup() }
      case .onboardingRetryPolish:
        return onboardingCommand(args, allowed: []) { $0.retryPolish() }
      case .onboardingStallMain:
        return onboardingCommand(args, allowed: ["seconds"]) { $0.stallMain(args) }
      case .onboardingGoto:
        return onboardingCommand(args, allowed: ["step"]) { $0.goto(args) }
      case .onboardingSend:
        // #4845: `pick` and `visit` target a Skip ahead or Keep waiting press.
        return await onboardingAsyncCommand(
          args, allowed: ["event", "value", "provider", "model", "pick", "visit"]
        ) {
          await $0.send(args)
        }
      case .dictationStart:
        return await dictation.start(args)
      case .dictationStop:
        return await dictation.stop(args)
      case .dictationCancel:
        return await dictation.cancel(args)
      case .dictationReceipt:
        return dictation.receipt(args)
      case .meetingStart:
        return await meetings.start(args)
      case .meetingImport:
        return meetings.startImport(args)
      case .meetingImportStatus:
        return meetings.importStatus(args)
      case .meetingStop:
        return await meetings.stop(args)
      case .meetingStatus:
        return meetings.status(args)
      case .meetingList:
        return meetings.list(args)
      case .meetingGet:
        return await meetings.get(args)
      case .meetingRetry:
        return await meetings.retry(args)
      case .meetingDeleteAudio:
        return await meetings.deleteAudio(args)
      case .meetingDelete:
        return await meetings.delete(args)
      case .meetingNotesGet:
        return await meetings.notesGet(args)
      case .meetingNotesSet:
        return await meetings.notesSet(args)
      case .meetingSummaryGet:
        return await meetings.summaryGet(args)
      case .meetingSummaryWrite:
        return await meetings.summaryWrite(args)
      case .meetingLive:
        return await meetings.live(args)
      case .meetingLiveWordsStatus:
        return await meetings.liveWordsStatus(args)
      case .meetingEgOneSlots:
        return await meetings.egOneSlots(args)
      case .meetingNoteAppsGet:
        return meetings.noteAppsGet(args)
      case .meetingNoteAppsSet:
        return await meetings.noteAppsSet(args)
      case .meetingNoteAppsPlaces:
        return await meetings.noteAppsPlaces(args)
      case .meetingSend:
        return await meetings.send(args)
      case .meetingSentGet:
        return await meetings.sentGet(args)
      case .meetingSentAct:
        return await meetings.sentAct(args)
      case .callSimulate:
        return calls.simulate(args)
      case .snippetsList:
        return await feature { await $0.snippetsList(args) }
      case .snippetsAdd:
        return await feature { await $0.snippetsAdd(args) }
      case .snippetsUpdate:
        return await feature { await $0.snippetsUpdate(args) }
      case .snippetsRemove:
        return await feature { await $0.snippetsRemove(args) }
      case .snippetsKeyword:
        return await feature { await $0.snippetsKeyword(args) }
      case .packsList:
        return await feature { $0.packsList(args) }
      case .packsSet:
        return await feature { $0.packsSet(args) }
      case .updatesStatus:
        return await feature { $0.updatesStatus(args) }
      case .updatesSet:
        return await feature { $0.updatesSet(args) }
      case .pillsList:
        return await feature { $0.pillsList(args) }
      case .pillsShow:
        return await feature { $0.pillsShow(args) }
      case .pillsStatus:
        return await feature { $0.pillsStatus(args) }
      case .pillsDismiss:
        return await feature { $0.pillsDismiss(args) }
      case .bluetoothStatus:
        return await feature { $0.bluetoothStatus(args) }
      case .bluetoothSet:
        return await feature { $0.bluetoothSet(args) }
      }
    }

    private func feature(_ run: @MainActor (DevControlFeatures) async -> Result) async -> Result {
      guard let features else { return .failure(.notWired, "this feature is not wired") }
      return await run(features)
    }

    // MARK: - Settings

    private enum KeyLookup {
      case success(SettingsManager.SettingKey)
      case failure(Result)
    }

    private func key(in args: [String: Any]) -> KeyLookup {
      guard let name = args["key"] as? String else {
        return .failure(.failure(.badArgs, "key must be a string"))
      }
      guard let key = DevControlSettings.key(named: name) else {
        return .failure(.failure(.unknownKey, "no such setting"))
      }
      return .success(key)
    }

    private func row(_ key: SettingsManager.SettingKey) -> [String: Any] {
      let entry = DevControlSettings.entry(key)
      return [
        "key": entry.name,
        "value": DevControlSettings.read(key, from: settings),
        "kind": entry.kind.rawValue,
        "legacy": entry.legacy,
      ]
    }

    /// `{key, value, force?}`. `force` must be a JSON boolean when present.
    private func set(_ args: [String: Any]) -> Result {
      let key: SettingsManager.SettingKey
      switch self.key(in: args) {
      case .failure(let result): return result
      case .success(let found): key = found
      }
      guard let value = args["value"] else {
        return .failure(.badArgs, "value is required")
      }
      var force = false
      if let raw = args["force"] {
        guard let flag = DevControlSettings.Codec.bool(raw) else {
          return .failure(.badArgs, "force must be a boolean")
        }
        force = flag
      }
      switch DevControlSettings.write(
        key, value: value, force: force, context: writeContext, to: settings)
      {
      case .written(let forced):
        var payload = row(key)
        payload["forced"] = forced
        return .ok(payload, forced: forced)
      case .refused(let code, let message):
        return .error(
          code: ErrorCode(rawValue: code)?.rawValue ?? ErrorCode.badValue.rawValue, message: message
        )
      }
    }

    /// `{code}`: a language picker row code (`de`, `en`, `en-gb`, ...) or `auto`. The reply
    /// reads both fields back, so it reports what the picker's path actually set.
    private func setLanguage(_ args: [String: Any]) -> Result {
      guard Set(args.keys) == ["code"], let code = args["code"] as? String else {
        return .failure(.badArgs, "language.set takes code only, a string")
      }
      switch DevControlSettings.setLanguage(code, to: settings) {
      case .written:
        return .ok([
          "languageMode": DevControlSettings.read(.languageMode, from: settings),
          "englishSpelling": DevControlSettings.read(.englishSpelling, from: settings),
        ])
      case .refused(let code, let message):
        return .error(
          code: ErrorCode(rawValue: code)?.rawValue ?? ErrorCode.badValue.rawValue, message: message
        )
      }
    }

    /// `{deviceUID, channel}`: a zero-based input of one connected device. The reply reads
    /// back the input the row shows for that device afterwards.
    private func setChannel(_ args: [String: Any]) -> Result {
      guard Set(args.keys) == ["deviceUID", "channel"],
        let uid = args["deviceUID"] as? String, !uid.isEmpty,
        let raw = args["channel"],
        let channel = DevControlSettings.Codec.exactInteger(raw, Int.self)
      else {
        return .failure(.badArgs, "channel.set takes deviceUID (a string) and channel (an integer)")
      }
      switch DevControlSettings.setChannel(channel, for: uid, context: writeContext, to: settings) {
      case .written:
        let count = writeContext.inputChannelCounts()[uid] ?? 0
        return .ok([
          "deviceUID": uid,
          "channel": InputChannelSettings.selection(
            for: uid, inputChannelCount: count, in: settings.inputChannelByDeviceUID),
        ])
      case .refused(let code, let message):
        return .error(
          code: ErrorCode(rawValue: code)?.rawValue ?? ErrorCode.badValue.rawValue, message: message
        )
      }
    }

    /// `{role, keyCode, modifiers}`: a Keybinds row's whole shortcut. `role` is a
    /// `ShortcutRole` raw value (`record`, `cancel`, `recordUnpolished`, `recordTranslated`,
    /// `quickAdd`, `pasteLast`, `copyLast`, `toggleMeeting`); `modifiers` is the `NSEvent.ModifierFlags` raw value. The reply reads back
    /// the stored binding, so it shows what was saved.
    private func setShortcut(_ args: [String: Any]) -> Result {
      guard Set(args.keys) == ["role", "keyCode", "modifiers"],
        let role = (args["role"] as? String).flatMap(ShortcutRole.init(rawValue:)),
        let rawKeyCode = args["keyCode"],
        let keyCode = DevControlSettings.Codec.uint16(rawKeyCode),
        let rawModifiers = args["modifiers"],
        let modifiers = DevControlSettings.Codec.modifiers(rawModifiers)
      else {
        return .failure(
          .badArgs,
          "shortcut.set takes role (\(Self.shortcutRoleList)), "
            + "keyCode (0 to 127 for checked writes) and modifiers (a modifier-flags integer)")
      }
      switch DevControlSettings.setShortcut(
        role, keyCode: keyCode, modifiers: modifiers, to: settings)
      {
      case .written:
        guard
          case .keyboard(let savedCode, let savedModifiers) = ShortcutSettings.binding(
            for: role, in: settings)
        else {
          return .ok(["role": role.rawValue, "binding": NSNull()])
        }
        return .ok([
          "role": role.rawValue,
          "keyCode": Int(savedCode),
          "modifiers": savedModifiers.rawValue,
        ])
      case .refused(let code, let message):
        return .error(
          code: ErrorCode(rawValue: code)?.rawValue ?? ErrorCode.badValue.rawValue, message: message
        )
      }
    }

    /// Every role the shortcut commands accept, in severity order, for their usage text.
    private static var shortcutRoleList: String {
      let names = ShortcutRole.allCases.map(\.rawValue)
      return names.dropLast().joined(separator: ", ") + " or " + (names.last ?? "")
    }

    /// `{role}`: clears an optional Keybinds shortcut back to `.unbound`.
    private func clearShortcut(_ args: [String: Any]) -> Result {
      guard Set(args.keys) == ["role"],
        let role = (args["role"] as? String).flatMap(ShortcutRole.init(rawValue:))
      else {
        return .failure(
          .badArgs,
          "shortcut.clear takes role (\(Self.shortcutRoleList)) only"
        )
      }
      switch DevControlSettings.clearShortcut(role, in: settings) {
      case .written:
        return .ok(["role": role.rawValue, "binding": NSNull()])
      case .refused(let code, let message):
        return .error(
          code: ErrorCode(rawValue: code)?.rawValue ?? ErrorCode.badValue.rawValue, message: message
        )
      }
    }

    // MARK: - Keys

    /// The provider argument: a cloud polish provider's `LLMProvider` raw value only.
    private func credentialProvider(_ raw: Any?) -> CredentialProvider? {
      (raw as? String).flatMap(LLMProvider.init(rawValue:)).flatMap(CredentialProvider.init)
    }

    /// `{provider, value}`. The value is used for the store and nothing else: no reply, log
    /// line or error message carries it. Admission matches the screen's Save, which is
    /// enabled for any non-empty field and stores it as typed.
    private func setKey(_ args: [String: Any]) async -> Result {
      guard Set(args.keys) == ["provider", "value"] else {
        return .failure(.badArgs, "keys.set takes provider and value only")
      }
      guard let provider = credentialProvider(args["provider"]) else {
        return .failure(.badValue, "provider must be openAI, gemini or claude")
      }
      guard let value = args["value"] as? String, !value.isEmpty else {
        return .failure(.badArgs, "value must be a non-empty string")
      }
      // Never hold the synchronous dev-write attribution flag across storage suspension.
      // Discovery's later model repair retains its own system-write attribution.
      let admission = credentials.admit(provider, settings: settings, surface: .dictation)
      let outcome = await credentials.save(
        value, for: provider, settings: settings,
        surface: .dictation, admission: admission)
      switch outcome {
      case .failed:
        return .failure(.storeFailed, "the key store refused the save; the key is now unknown")
      case .stored:
        // The key check runs on; this reply is the store's acceptance, never its verdict.
        return .ok(keyReply(provider, extra: ["stored": true, "validation": "started"]))
      }
    }

    /// `{provider}`.
    private func clearKey(_ args: [String: Any]) async -> Result {
      guard Set(args.keys) == ["provider"] else {
        return .failure(.badArgs, "keys.clear takes provider only")
      }
      guard let provider = credentialProvider(args["provider"]) else {
        return .failure(.badValue, "provider must be openAI, gemini or claude")
      }
      let admission = credentials.admit(provider, settings: settings, surface: .dictation)
      let outcome = await credentials.clear(provider, settings: settings, admission: admission)
      switch outcome {
      case .failed:
        return .failure(.storeFailed, "the key store refused the clear; the key is now unknown")
      case .cleared:
        return .ok(keyReply(provider, extra: ["cleared": true]))
      }
    }

    private func chatGPTReply() async -> Result {
      guard let chatGPT else { return .failure(.notWired, "the ChatGPT sign-in is not wired") }
      var reply: [String: Any] = await ChatGPTSessionStore.shared.diagnosticsForTesting()
      reply["mode"] = settings.openAIAuthMode.rawValue
      reply["phase"] = "\(chatGPT.phase)"
      reply["models"] = chatGPT.account.models.map(\.id)
      reply["revocation_unconfirmed"] = chatGPT.revocationUnconfirmed
      return .ok(reply)
    }

    private func keyReply(_ provider: CredentialProvider, extra: [String: Any]) -> [String: Any] {
      var reply = extra
      reply["provider"] = provider.llmProvider.rawValue
      reply["presence"] = Self.project(statusSources.savedKeyState(provider.llmProvider))
      return reply
    }

    // MARK: - Status

    /// One point-in-time reading. A download or a switch can move on the next instant, so
    /// this is never a completion receipt.
    ///
    /// `selectedBackend` is the live setting; `engine.selected` is the coordinator's
    /// published snapshot of it. They can differ for the moment between a settings change
    /// and the coordinator's next reconcile, so both are reported.
    private func status() -> [String: Any] {
      let engine = statusSources.engineStatus()
      let switchFailure: Any
      let switchPhase: String
      switch engine.switchPhase {
      case .idle:
        switchPhase = "idle"
        switchFailure = NSNull()
      case .switching:
        switchPhase = "switching"
        switchFailure = NSNull()
      case .failed(let reason):
        // A stable non-PII token by `EngineStatus.SwitchPhase`'s own contract.
        switchPhase = "failed"
        switchFailure = reason
      }
      let driver = Self.project(statusSources.driverState(engine.active.family))
      var savedKeys: [String: Any] = [:]
      for provider in SavedKeyPresence.cloudProviders {
        savedKeys[provider.rawValue] = Self.project(statusSources.savedKeyState(provider))
      }
      return [
        "selectedBackend": settings.selectedSpeechModel.rawValue,
        "engine": [
          "selected": engine.selected.rawValue,
          "active": engine.active.rawValue,
          "diverged": engine.isDiverged,
          "selectedReadiness": Self.project(engine.selectedReadiness),
          "activeReadiness": Self.project(engine.activeReadiness),
          "selectedInstalled": engine.selectedInstalled,
          "switchPhase": switchPhase,
          "switchFailure": switchFailure,
          "blockedReason": engine.blockedReason?.rawValue as Any? ?? NSNull(),
          "warmInFlight": engine.warmInFlight?.rawValue as Any? ?? NSNull(),
          "isSwitching": statusSources.isSwitching(),
        ] as [String: Any],
        "activeDriver": [
          "backend": engine.active.rawValue,
          "state": driver.state,
          "reason": driver.reason as Any? ?? NSNull(),
        ] as [String: Any],
        "parakeetDelivery": Self.project(statusSources.parakeetDelivery()),
        "whisperSetup": Self.project(statusSources.whisperSetup()),
        "fileImportRunning": statusSources.isFileImportRunning(),
        "savedKeys": savedKeys,
      ]
    }

    static func project(_ readiness: ASREngineReadiness) -> String {
      switch readiness {
      case .notReady: return "notReady"
      case .warming: return "warming"
      case .ready: return "ready"
      }
    }

    /// `PipelineState.telemetryLabel` folds advisory into "error" on purpose for its
    /// series; a UAT script needs the two apart, so this mapping is its own.
    static func project(_ state: PipelineState) -> (state: String, reason: String?) {
      switch state {
      case .idle: return ("idle", nil)
      case .loadingModel: return ("loadingModel", nil)
      case .recording: return ("recording", nil)
      case .transcribing: return ("transcribing", nil)
      case .polishing: return ("polishing", nil)
      case .complete: return ("complete", nil)
      case .error(let reason): return ("error", reason.rawValue)
      case .advisory(let reason):
        switch reason {
        case .zeroSignal: return ("advisory", "zeroSignal")
        case .vadGateNoSpeech: return ("advisory", "vadGateNoSpeech")
        case .noTransport: return ("advisory", "noTransport")
        }
      }
    }

    /// The failure keeps its class only: `detail` and the failing source name are for the
    /// local log, not for a reply a script may print.
    static func project(_ state: DeliveryState) -> [String: Any] {
      switch state {
      case .notReady:
        return ["state": "notReady"]
      case .preparing(let validatingExistingCache):
        return ["state": "preparing", "validatingExistingCache": validatingExistingCache]
      case .downloading(let fraction, let bytesWritten, let totalBytes):
        return [
          "state": "downloading", "fractionCompleted": finite(fraction),
          "bytesWritten": bytesWritten, "totalBytes": totalBytes,
        ]
      case .verifying:
        return ["state": "verifying"]
      case .admitted:
        return ["state": "admitted"]
      case .cancelled(let resumable):
        return ["state": "cancelled", "resumable": resumable]
      case .failed(let failure):
        return ["state": "failed", "reason": failure.reason.rawValue]
      }
    }

    /// The download's status line and the error's text are screen copy, so they stay out.
    private static func project(_ state: WhisperSetupState) -> [String: Any] {
      switch state {
      case .checking: return ["state": "checking"]
      case .notDownloaded: return ["state": "notDownloaded"]
      case .downloading(let progress, _):
        return ["state": "downloading", "progress": finite(progress)]
      case .paused: return ["state": "paused"]
      case .ready: return ["state": "ready"]
      case .error: return ["state": "error"]
      }
    }

    private static func project(_ state: SavedKeyState) -> String {
      switch state {
      case .present: return "present"
      case .absent: return "absent"
      case .unknown: return "unknown"
      }
    }

    /// JSON has no NaN or infinity; a non-finite number becomes null instead of making the
    /// whole reply unencodable.
    private static func finite(_ value: Double) -> Any {
      value.isFinite ? value : NSNull()
    }

    // MARK: - Models

    /// `{}`: press one model button, then read that engine's state. The state is the
    /// instant after the press: an owner that refused or had nothing to do leaves it as it
    /// was, and one that scheduled work may not have moved it yet. Poll `status` for
    /// progress; this reply is never a completion receipt.
    private func model(
      _ backend: ASRBackendType, _ action: String, _ args: [String: Any],
      _ press: @MainActor () -> Void
    ) -> Result {
      guard !unexpectedKeys(args, allowed: []) else {
        return .failure(.badArgs, "model commands take no arguments")
      }
      press()
      let state: [String: Any]
      switch backend {
      case .parakeet: state = Self.project(statusSources.parakeetDelivery())
      case .whisper: state = Self.project(statusSources.whisperSetup())
      case .cohere:
        return .failure(.badArgs, "name a Cohere size")
      }
      return .ok(["backend": backend.rawValue, "action": action, "state": state])
    }

    /// `{size}`: press one EG-1 size's button, then read that size's install state. The size
    /// is required and must be a known one: a missing or unknown size is refused, never read
    /// as the full size. Like the other model commands, the reply is the instant after the
    /// press and is never a completion receipt.
    private func egOneModel(
      _ action: String, _ args: [String: Any], _ press: @MainActor (EGOneSize) -> Void
    ) -> Result {
      guard !unexpectedKeys(args, allowed: ["size"]) else {
        return .failure(.badArgs, "EG-1 model commands take only size")
      }
      guard let raw = args["size"] as? String, let size = EGOneSize(rawValue: raw) else {
        return .failure(
          .badArgs,
          "size must be one of: " + EGOneSize.allCases.map(\.rawValue).joined(separator: ", "))
      }
      press(size)
      return .ok([
        "model": "egone", "size": size.rawValue, "action": action,
        "state": Self.project(models.egOneState(size)),
      ])
    }

    /// S1-mini's Download/Resume (refused when its runtime does not accept a start) and Cancel.
    /// The reply is the instant after the press, never a completion receipt.
    private func s1MiniModel(_ action: String, _ args: [String: Any]) -> Result {
      guard args.isEmpty else {
        return .failure(.badArgs, "S1-mini model commands take no arguments")
      }
      guard let download = models.s1MiniDownload, let cancel = models.s1MiniCancel,
        let state = models.s1MiniState
      else { return .failure(.notWired, "S1-mini is not wired") }
      if action == "download" {
        guard download() else {
          return .failure(
            .rejected, "S1-mini did not accept a download start (\(Self.project(state())))")
        }
      } else {
        cancel()
      }
      return .ok(["model": "s1mini", "action": action, "state": Self.project(state())])
    }

    private func egmModel(_ action: String, _ args: [String: Any]) -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "EG-M model commands take no arguments") }
      guard let download = models.egmDownload, let cancel = models.egmCancel,
        let remove = models.egmRemove, let state = models.egmState
      else { return .failure(.notWired, "EG-M is not wired") }
      switch action {
      case "download":
        guard download() else {
          return .failure(.rejected, "EG-M did not accept a download start")
        }
      case "cancel":
        cancel()
      case "remove":
        remove()
      case "status":
        break
      default:
        return .failure(.badArgs, "unknown EG-M action")
      }
      let projected: [String: Any] = state().map { Self.project($0) } ?? ["state": "unavailable"]
      return .ok(["model": "egm", "action": action, "state": projected])
    }

    /// #5414: `{}`: press one Cohere model's button, then read that model's state. Like the
    /// other model commands the reply is the instant after the press, never a completion
    /// receipt. A refused Download or Remove is reported with the state it left.
    private func cohereModel(_ id: SpeechModelID, _ action: String, _ args: [String: Any]) -> Result
    {
      guard args.isEmpty else {
        return .failure(.badArgs, "Cohere model commands take no arguments")
      }
      let accepted: Bool
      switch action {
      case "download": accepted = models.cohereDownload(id)
      case "remove": accepted = models.cohereRemove(id)
      case "use":
        models.cohereUse(id)
        accepted = true
      case "cancel":
        models.cohereCancel(id)
        accepted = true
      default: accepted = true  // status only reads
      }
      let state: [String: Any] = models.cohereState(id) ?? ["state": "unavailable"]
      guard accepted else {
        return .failure(.rejected, "\(id.rawValue) did not accept \(action) (\(state))")
      }
      return .ok(["model": id.rawValue, "action": action, "state": state])
    }

    private func onboardingCommand(
      _ args: [String: Any], allowed: Set<String>,
      _ run: @MainActor (DevControlOnboarding) -> Result
    ) -> Result {
      guard let onboarding else { return .failure(.notWired, "onboarding is not wired") }
      guard !unexpectedKeys(args, allowed: allowed) else {
        return .failure(.badArgs, "unexpected arguments for this onboarding command")
      }
      return run(onboarding)
    }

    private func onboardingAsyncCommand(
      _ args: [String: Any], allowed: Set<String>,
      _ run: @MainActor (DevControlOnboarding) async -> Result
    ) async -> Result {
      guard let onboarding else { return .failure(.notWired, "onboarding is not wired") }
      guard !unexpectedKeys(args, allowed: allowed) else {
        return .failure(.badArgs, "unexpected arguments for this onboarding command")
      }
      return await run(onboarding)
    }

    private static func project(_ state: EGOneInstallState?) -> [String: Any] {
      switch state {
      case nil: return ["state": "noRuntime"]
      case .notInstalled: return ["state": "notInstalled"]
      case .downloading(let fraction, let upgrade):
        return [
          "state": "downloading", "fractionCompleted": finite(fraction),
          "upgrade": upgrade != nil,
        ]
      case .verifying: return ["state": "verifying"]
      case .installed(let version): return ["state": "installed", "version": version ?? NSNull()]
      case .paused: return ["state": "paused"]
      case .updatePaused(let resumable, _):
        return ["state": "updatePaused", "resumable": resumable]
      case .failed(let failure): return ["state": "failed", "failure": failure.rawValue]
      }
    }

    // MARK: - History

    /// `{limit?, tab?}`: `limit` an integer from 1 to `maxHistoryLimit`; anything else is
    /// refused, never clamped. `tab` (#3147 PR2) one of `dictations`, `transcripts`,
    /// `meetings` keeps that tab's kind of row (no search or filters); omitted lists every
    /// visible row as before. Rows keep the owner's order (newest first). A summary carries no
    /// text and no file name, only fixed-size fields, so the reply's size is bounded by the limit.
    private func historyList(_ args: [String: Any]) async -> Result {
      var tab: HistoryTab?
      if let raw = args["tab"] {
        guard let name = raw as? String, let value = HistoryTab(rawValue: name) else {
          return .failure(.badArgs, "tab must be one of dictations, transcripts, meetings")
        }
        tab = value
      }
      var limit = Self.defaultHistoryLimit
      if let raw = args["limit"] {
        guard let value = DevControlSettings.Codec.exactInteger(raw, Int.self),
          (1...Self.maxHistoryLimit).contains(value)
        else {
          return .failure(.badArgs, "limit must be an integer from 1 to \(Self.maxHistoryLimit)")
        }
        limit = value
      }
      let rows: [Transcript]
      do { rows = try await history.visibleTranscripts() } catch {
        return .failure(.catalogUnavailable, "could not read saved History")
      }
      let visible = rows.filter { row in
        switch tab {
        case nil: return true
        case .dictations: return !row.isImported && !row.isMeeting
        case .transcripts: return row.isImported
        case .meetings: return row.isMeeting
        }
      }
      return .ok([
        "rows": visible.prefix(limit).map(Self.summary),
        "total": visible.count,
        "limit": limit,
      ])
    }

    /// `{id}`: a UUID string of one row History offers now. A row that expired or was
    /// deleted since the client last looked is `notFound`, never a neighbour.
    private func historyGet(_ args: [String: Any]) async -> Result {
      switch await historyRow(args) {
      case .success(let row): return .ok(["row": Self.detail(row)])
      case .failure(let failure): return failure
      }
    }

    /// #4798 `{id}`: deletes ONE dictation or import row through History's own Delete
    /// (text and recordings). The row is read first exactly as `history.get` reads it, so an
    /// unknown or expired id is `notFound` and the owner is never called; a meeting's row is
    /// refused (`meeting.delete` owns meetings). `checkFailed` can mean the text went but a
    /// recording file could not be removed; `history.get` answering `notFound` afterwards
    /// proves only that the row is gone. One id per call; no pattern or bulk form.
    private func historyDelete(_ args: [String: Any]) async -> Result {
      guard let delete = history.delete else {
        return .failure(.notWired, "History delete was not handed to the door")
      }
      let row: Transcript
      switch await historyRow(args) {
      case .success(let found): row = found
      case .failure(let failure): return failure
      }
      if row.isMeeting || row.meetingID != nil {
        return .failure(.badArgs, "this row belongs to a meeting: use meeting.delete")
      }
      switch await delete(row.id) {
      case .removed: return .ok(["deleted": row.id.uuidString])
      case .alreadyAbsent: return .failure(.notFound, "no visible History row has that id")
      case .skipped: return .failure(.checkFailed, "History kept the row on purpose")
      case .failed:
        // The text can already be gone while a recording file stayed: a retry then answers
        // notFound before any cleanup, so say so instead of "not deleted".
        return .failure(
          .checkFailed,
          "deletion did not fully complete: the row may be gone while a recording file remains")
      }
    }

    private enum RowLookup {
      case success(Transcript)
      case failure(Result)
    }

    /// The one row `{id}` names, read as History offers it now.
    private func historyRow(_ args: [String: Any]) async -> RowLookup {
      guard let raw = args["id"] as? String, let id = UUID(uuidString: raw) else {
        return .failure(.failure(.badArgs, "id must be a UUID string"))
      }
      let saved: Transcript?
      do {
        if let read = history.savedRow {
          saved = try await read(id)
        } else {
          saved = try await history.visibleTranscripts().first { $0.id == id }
        }
      } catch {
        return .failure(.failure(.catalogUnavailable, "could not read the saved History row"))
      }
      guard let row = saved else {
        return .failure(.failure(.notFound, "no visible History row has that id"))
      }
      return .success(row)
    }

    private static let timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private static func summary(_ row: Transcript) -> [String: Any] {
      [
        "id": row.id.uuidString,
        "createdAt": row.createdAt.formatted(timestamp),
        "kind": row.isMeeting ? "meeting" : row.isImported ? "import" : "dictation",
        "pending": row.escapeRecoveredAt != nil,
        "backend": row.backendType.rawValue,
        "duration": finite(row.duration),
        "textBytes": row.text.utf8.count,
        "hasPolishedText": row.polishedText != nil,
        "hasProcessedText": row.processedText != nil,
        // #3147 PR2: the text History uses for a dictation; null for rows that take none.
        "preferredVersion": row.isImported || row.isMeeting
          ? NSNull() as Any : row.effectivePreferredVersion.rawValue as Any,
      ]
    }

    /// The row's own fields, each as stored: raw ASR text, AI-polished text and the
    /// deterministic processed text stay three separate fields, and a missing one is null.
    private static func detail(_ row: Transcript) -> [String: Any] {
      var detail = summary(row)
      detail["text"] = row.text
      detail["polishedText"] = row.polishedText as Any? ?? NSNull()
      detail["processedText"] = row.processedText as Any? ?? NSNull()
      detail["language"] = row.language as Any? ?? NSNull()
      detail["processingTime"] = finite(row.processingTime)
      detail["llmProvider"] = row.llmProvider as Any? ?? NSNull()
      detail["llmModel"] = row.llmModel as Any? ?? NSNull()
      detail["isRecovered"] = row.isRecovered as Any? ?? NSNull()
      detail["inputDeviceWasRemoved"] = row.inputDeviceWasRemoved as Any? ?? NSNull()
      detail["escapeRecoveredAt"] =
        row.escapeRecoveredAt.map { $0.formatted(timestamp) as Any } ?? NSNull()
      detail["importedFileName"] = row.importedFileName as Any? ?? NSNull()
      // #3147 PR2: the text History shows and delivers, beside the stored fields above.
      detail["historyText"] = row.historyText
      return detail
    }

    // MARK: - Words

    /// Each word command names the only argument keys it accepts. Any other key (an id on
    /// add, a source, a usage count) is refused rather than ignored, so a script never
    /// believes it set a field the screens do not let a person set.
    private func unexpectedKeys(_ args: [String: Any], allowed: Set<String>) -> Bool {
      !Set(args.keys).isSubset(of: allowed)
    }

    /// The aliases argument: an array whose every element is a string. One non-string
    /// element refuses the whole request; nothing is dropped.
    private enum AliasesArgument {
      case absent
      case value([String])
      case invalid
    }

    private func aliases(in args: [String: Any]) -> AliasesArgument {
      guard let raw = args["aliases"] else { return .absent }
      guard let array = raw as? [Any] else { return .invalid }
      var strings: [String] = []
      for element in array {
        guard let string = element as? String else { return .invalid }
        strings.append(string)
      }
      return .value(strings)
    }

    private func id(in args: [String: Any]) -> UUID? {
      (args["id"] as? String).flatMap(UUID.init(uuidString:))
    }

    /// `{}`: the coordinator's list, in its order.
    private func wordsList(_ args: [String: Any]) -> Result {
      guard !unexpectedKeys(args, allowed: []) else {
        return .failure(.badArgs, "words.list takes no arguments")
      }
      return .ok(["words": words.customWords.map(Self.project)])
    }

    /// `{word, aliases?}`. The coordinator owns trimming, the storable-value check,
    /// duplicates and bringing back a deleted built-in, so the reply reads what the list
    /// holds after the call instead of assuming a new row:
    /// - `created`: the list now holds the row this request made.
    /// - `restored`: a deleted built-in came back under its own id.
    /// - `existing`: a word with that spelling was already there (here, or saved by another
    ///   window first); nothing new was made.
    /// - `unchanged`: the owner accepted the request and the list holds no such word (a
    ///   blank word, which the owner ignores).
    private func wordsAdd(_ args: [String: Any]) async -> Result {
      guard !unexpectedKeys(args, allowed: ["word", "aliases"]) else {
        return .failure(.badArgs, "words.add takes word and aliases only")
      }
      guard let canonical = args["word"] as? String else {
        return .failure(.badArgs, "word must be a string")
      }
      let newAliases: [String]
      switch aliases(in: args) {
      case .absent: newAliases = []
      case .value(let value): newAliases = value
      case .invalid: return .failure(.badArgs, "aliases must be an array of strings")
      }
      let candidate = CustomWord(canonical: canonical, aliases: newAliases)
      let beforeIDs = Set(words.customWords.map(\.id))
      if let message = await words.add(candidate) {
        return .failure(.rejected, message)
      }
      let spelling = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
      guard
        !spelling.isEmpty,
        let match = words.customWords.first(where: {
          $0.canonical.caseInsensitiveCompare(spelling) == .orderedSame
        })
      else {
        return .ok(["outcome": "unchanged", "word": NSNull()])
      }
      let outcome: String
      if match.id == candidate.id {
        outcome = "created"
      } else if !beforeIDs.contains(match.id) && match.source == .builtin {
        outcome = "restored"
      } else {
        outcome = "existing"
      }
      return .ok(["outcome": outcome, "word": Self.project(match)])
    }

    /// `{id, word?, aliases?}`: at least one of word and aliases. Only the supplied fields
    /// are sent, as changes against the row as listed now, and merged onto the saved word
    /// (#4086); `aliases: []` clears them. The reply's outcome is `updated`, `unchanged`,
    /// `targetGone` (another window deleted the word first) or `conflict` (a change saved
    /// meanwhile overlaps).
    private func wordsUpdate(_ args: [String: Any]) async -> Result {
      guard !unexpectedKeys(args, allowed: ["id", "word", "aliases"]) else {
        return .failure(.badArgs, "words.update takes id, word and aliases only")
      }
      guard let id = id(in: args) else {
        return .failure(.badArgs, "id must be a UUID string")
      }
      var newCanonical: String?
      if let raw = args["word"] {
        guard let string = raw as? String else {
          return .failure(.badArgs, "word must be a string")
        }
        newCanonical = string
      }
      let newAliases: [String]?
      switch aliases(in: args) {
      case .absent: newAliases = nil
      case .value(let value): newAliases = value
      case .invalid: return .failure(.badArgs, "aliases must be an array of strings")
      }
      guard newCanonical != nil || newAliases != nil else {
        return .failure(.badArgs, "give word, aliases or both")
      }
      guard let base = words.customWords.first(where: { $0.id == id }) else {
        return .failure(.notFound, "no word has that id")
      }
      var draft = base
      if let newCanonical { draft.canonical = newCanonical }
      if let newAliases { draft.aliases = newAliases }
      switch await words.edit(CustomWordEditRequest(base: base, draft: draft)) {
      case .refused(let message):
        return .failure(.rejected, message)
      case .done(.saved(_, let after)):
        return .ok(["outcome": "updated", "word": Self.project(after)])
      case .done(.unchanged(let current)):
        return .ok(["outcome": "unchanged", "word": Self.project(current)])
      case .done(.targetGone):
        return .ok(["outcome": "targetGone", "word": NSNull()])
      case .done(.conflict(let current)):
        return .ok(["outcome": "conflict", "word": Self.project(current)])
      }
    }

    /// `{id}`. Removing a built-in records its deletion, as the screen does.
    private func wordsRemove(_ args: [String: Any]) async -> Result {
      guard !unexpectedKeys(args, allowed: ["id"]) else {
        return .failure(.badArgs, "words.remove takes id only")
      }
      guard let id = id(in: args) else {
        return .failure(.badArgs, "id must be a UUID string")
      }
      guard words.customWords.contains(where: { $0.id == id }) else {
        return .failure(.notFound, "no word has that id")
      }
      if let message = await words.remove(id: id).failure {
        return .failure(.rejected, message)
      }
      let stillListed = words.customWords.contains { $0.id == id }
      return .ok(["outcome": stillListed ? "stillListed" : "removed", "id": id.uuidString])
    }

    private static func project(_ word: CustomWord) -> [String: Any] {
      [
        "id": word.id.uuidString,
        "word": word.canonical,
        "aliases": word.aliases,
        "learnedAliases": word.learnedAliases,
        "source": word.source.rawValue,
        "category": word.category.rawValue,
        "priority": word.priority,
        "forceReplace": word.forceReplace,
        "caseSensitive": word.caseSensitive,
        "frequencyUsed": word.frequencyUsed,
        "lastUsed": word.lastUsed.map { $0.formatted(timestamp) as Any } ?? NSNull(),
        "enrichmentPending": word.enrichmentPending,
      ]
    }
  }
#endif
