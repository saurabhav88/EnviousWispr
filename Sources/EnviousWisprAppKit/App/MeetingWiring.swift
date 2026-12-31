import AppKit
import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLivePreview
import EnviousWisprNoteApps
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import EnviousWisprStorage
import Foundation

/// Builds EnviousMeet's coordinator from the app's owners (#3972 C4a), so the composition root
/// adds one call instead of a page of closures.
///
/// What it connects, and why each piece is separate from dictation:
/// - The final pass's engine through `MeetingParakeetRoute` (#4052), one decode at a time
///   (#3973 C1): dictation's own loaded Parakeet under the shared engine lease when dictation
///   runs Parakeet (one copy; a dictation press waits for the current decode, then goes first),
///   else its own `MeetingParakeetEngine`. The live preview
///   keeps its own engine. Either way behind the model-use gate the delivery controller owns, so
///   no install changes under a meeting load or decode (R26).
/// - Dictation activity read from the same facts the engine switch reads, so a pass unit never
///   starts while the user dictates (R25).
/// - History through `TranscriptCoordinator`, with EnviousMeet as the deletion authority of its
///   rows (R12, R19).
@MainActor
enum MeetingWiring {
  struct Inputs {
    let store: MeetingStore
    let settings: SettingsManager
    let permissions: PermissionsService
    let otherAudioHold: OtherAudioHold
    let transcriptCoordinator: TranscriptCoordinator
    /// True when no dictation is starting, recording, transcribing, polishing or pasting.
    let isDictationIdle: @MainActor () -> Bool
    /// Poked by owners of dictation-activity inputs that Observation cannot see.
    let dictationWakes: MeetingWakeSignal
    /// #4052: dictation's engine as the final pass shares it (`MeetingParakeetRoute`).
    let sharedEngine: SharedEngine
    let memoryPressure: MeetingMemoryPressure
    let offlineModeAdmission: ASRManager
    /// The installed, admitted model a meeting may load (`ParakeetUpgradeCoordinator`).
    let meetingSelection: @MainActor () async -> ParakeetModelSelection?
    /// #4578: whether Parakeet is on this Mac (`SpeechModelLibrary`): a pass asks fresh, the
    /// Transcribe again menu reads the settled answer.
    var parakeet: ParakeetInstallation
    /// The delivery controller's gate; never a second one.
    let modelUseGate: MeetingModelUseGate
    /// The live Parakeet delivery switch (R32).
    let isDeliveryEnabled: @MainActor () -> Bool
    /// Meeting work started or ended, or its engine was released: offer an owed Ultra
    /// activation again.
    let workChanged: @MainActor () -> Void
    let log: @MainActor (String) -> Void
    /// The AI Polish keys, for meeting summaries (#3972 R44).
    let keychain: KeychainManager
    /// The cloud model list in use now (`CloudModelListHolder.snapshot`), read once
    /// per summary attempt by `MeetingSummaryOwner`.
    let cloudModelList: @MainActor () -> CloudModelList?
    /// #5652: which notes apps are on.
    let noteApps: NoteAppsModel
    var noteDestinations: [NoteApp: any NoteDestination] = [.obsidian: ObsidianDestination()]
    /// Opens a sent note, or shows its file in Finder when no app takes the address.
    var showNote: @MainActor (URL, _ orFile: URL?) -> Void = { url, file in
      guard !NSWorkspace.shared.open(url), let file else { return }
      NSWorkspace.shared.activateFileViewerSelecting([file])
    }
    /// The `meeting.note_sent` emitter.
    var emitNoteSent: @MainActor (MeetingNoteSentTelemetry) -> Void = {
      TelemetryService.shared.trackMeetingNoteSent($0)
    }
    var egmSummaryEngine: EGMSummaryEngine?
    var isEGMWaitingForDownload: @MainActor () -> Bool = { false }
    var presentSummaryLimit:
      @MainActor (MeetingSummaryOwner.LimitFailure, @escaping @MainActor () -> Bool) -> Void = {
        _, _ in
      }
    /// The `meeting.ended` emitter (`TelemetryService.trackMeetingEnded` in production).
    var emitMeetingEnded: @MainActor (MeetingEndedTelemetry) -> Void = {
      TelemetryService.shared.trackMeetingEnded($0)
    }
    /// #4121: the `meeting.call_sound_capture` emitter, on the main actor.
    var emitCallSoundCapture: @MainActor (CallSoundChangeReport) -> Void = { report in
      TelemetryService.shared.trackMeetingCallSoundCapture(
        outcome: report.outcome, reason: report.reason, configuredRateHz: report.configuredRateHz,
        nominalRateHz: report.nominalRateHz, measuredRateBucket: report.measuredRateBucket,
        outputTransport: report.outputTransport)
    }
    /// #4012: whether a detected Start is still wanted (`CallDetectionCoordinator`), asked
    /// before the meeting is created. Late-bound: call detection is built after the meetings.
    var detectedStartWanted: @MainActor () async -> Bool = { true }
    /// Notifies call detection when `MeetingCoordinator.phase` changes (clock-demand arming only).
    var onPhaseChange: @MainActor () -> Void = {}
    /// #4013 13B: call-source discovery, which every recording's speaker session reads.
    var callSources: (any CallSpeakerSources)?
    /// #4013 chunk 13A: starts the day's rules downloads without waiting for them
    /// (`RemoteRules.talker` and `RemoteRules.mute` `refreshIfDue`, each at most once a day). The
    /// app passes the live stores; tests never reach the network.
    var refreshRules: @Sendable () -> Void = {}
    /// The `meeting.summary_finished` emitter.
    var emitSummaryFinished: @MainActor (MeetingSummaryFinishedTelemetry) -> Void = {
      TelemetryService.shared.trackMeetingSummaryFinished($0)
    }
    /// The meeting's own Parakeet backend factory (the final pass while dictation runs
    /// Whisper). A seam so a test can prove the shared route builds none (#4052).
    var makeMeetingBackend: () -> any MeetingSpeechBackend = { ParakeetBackend() }
    var summaryPhysicalMemoryBytes: @MainActor () -> UInt64 = {
      ProcessInfo.processInfo.physicalMemory
    }
    /// #3973: the meeting's live words (built where the engines' routes are), or nil for none.
    var liveWords: MeetingLiveWords?
    /// Custom Words for live words, read once at each recording's start.
    var liveVocabulary: @MainActor () -> LivePreviewVocabulary = {
      LivePreviewVocabulary(lookups: nil, contextualPhrases: [], dictionaryEnabled: false)
    }
    /// #3973 C3: the Whisper final engine, or nil when this build has none to offer (every
    /// Whisper attempt then runs on Parakeet, reason `modelUnavailable`).
    var whisper: WhisperEngine?
    /// #5414: the two Cohere final engines, or nil when this build was given none (every Cohere
    /// attempt then runs on Parakeet, as for Whisper above).
    var cohere: CohereEngine?
    /// Speaker analysis of one track (bundled speaker models). A seam for the same tests.
    var analyzeSpeakers: @Sendable (MeetingTrackAudio) async -> MeetingSpeakerAnalysis = {
      await MeetingSpeakerAnalyzer.analyze($0)
    }
    var neuralSpeakersAvailable: @MainActor () async -> Bool = { false }
    var analyzeNeuralSpeakers: MeetingSpeakerSelection.Probe?
  }

  /// #4052: dictation's side of the shared Parakeet, as the bootstrapper owns it. The readiness
  /// drive and the unload-timer pair are the same closures Transcribe a File uses.
  struct SharedEngine {
    /// The shared engine lease, bound as `.meeting`.
    let admission: EngineAdmissionAccess
    /// The picked engine is running, or it is not installed (`EngineCoordinator.status`,
    /// observable, so a waiting pass wakes when it changes).
    let isSwitchSettled: @MainActor () -> Bool
    let activeBackend: @MainActor () -> ASRBackendType
    let ensureReady: @MainActor () async -> MeetingParakeetRoute.Readiness
    let isModelLoaded: @MainActor () -> Bool
    let isLoadOrUnloadInFlight: @MainActor () -> Bool
    let publishedSelection: @MainActor () -> ParakeetModelSelection?
    /// `ActiveEngineOperation.transcribe` with the meeting's transcript language (a code; nil
    /// leaves the language to the engine, #4105).
    let transcribe: @MainActor (_ samples: [Float], _ language: String?) async throws -> ASRResult
    let disarmEngineTimers: @MainActor () -> Void
    let rearmEngineTimers: @MainActor () -> Void
    let recoveryRecheck: @MainActor () -> Void
  }

  /// #3973 C3: the Whisper Large v3 Turbo final engine, as the bootstrapper owns it: the
  /// shared delivery's admitted model, dictation's backend (its preview-priority meeting
  /// decode) and the meeting's own copy.
  struct WhisperEngine {
    /// The admitted model file, read live (never the setup screen's cached state); nil when it
    /// is not downloaded or not admitted.
    let modelPath: @MainActor () async -> String?
    /// Model name and revision, for checkpoint identity.
    let modelIdentity: @MainActor () -> String?
    /// Model delivery is on: a meeting may read the installed model.
    let isDeliveryEnabled: @MainActor () -> Bool
    let transcribeShared:
      @MainActor (_ samples: [Float], _ language: String?) async throws -> ASRResult
    let ownLoad: @MainActor (_ modelPath: String) async throws -> Void
    let ownTranscribe:
      @MainActor (_ samples: [Float], _ language: String?) async throws -> ASRResult
    let ownUnload: @MainActor () async -> Void
    /// The setup screen's state is ready (display only; the pass checks the model itself).
    let isReadyForMenu: @MainActor () -> Bool
  }

  /// #4578: Parakeet's installation, as `SpeechModelLibrary` reports it.
  struct ParakeetInstallation {
    /// Read fresh (never a guess from an unknown answer).
    let installed: @MainActor () async -> Bool
    /// The settled answer now; unknown counts as not offered.
    let installedNow: @MainActor () -> Bool
  }

  /// #5414: the Cohere final engines, as the bootstrapper owns them: each size's admitted model,
  /// dictation's backend (its preview-priority meeting decode) and the meeting's own copy, which
  /// holds one size at a time.
  struct CohereEngine {
    /// Whether this size may run a meeting now (`SpeechModelLibrary.admits`), read fresh; false
    /// while it is being removed.
    let installed: @MainActor (SpeechModelID) async -> Bool
    /// Model delivery is on for this size: a meeting may read the installed model.
    let isDeliveryEnabled: @MainActor (SpeechModelID) -> Bool
    /// The size's admitted model file, read live.
    let modelPath: @MainActor (SpeechModelID) async -> String?
    /// The size's model name and revision, for checkpoint identity.
    let modelIdentity: @MainActor (SpeechModelID) -> String?
    /// The model dictation runs now. A size, never only the family: Large and Small are two
    /// models.
    let activeModel: @MainActor () -> SpeechModelID
    let transcribeShared:
      @MainActor (_ model: SpeechModelID, _ samples: [Float], _ language: String?) async throws ->
        ASRResult
    let ownLoad: @MainActor (_ model: SpeechModelID, _ modelPath: String) async throws -> Void
    let ownTranscribe:
      @MainActor (_ samples: [Float], _ language: String?) async throws -> ASRResult
    let ownUnload: @MainActor () async -> Void
    /// The settled installation fact (display only; the pass checks the model itself).
    let isReadyForMenu: @MainActor (SpeechModelID) -> Bool

    /// The file a meeting may load for `model` now, or nil.
    @MainActor func usablePath(_ model: SpeechModelID) async -> String? {
      guard isDeliveryEnabled(model), await installed(model) else { return nil }
      return await modelPath(model)
    }
  }

  /// #3973 C3, #4578, #5414: the engine a pass of an attempt runs on, from current availability
  /// (`SpeechJobAdmission.meetingModel`): the one it asked for when it can run and knows the
  /// language, else another downloaded one with the closed reason; nil when none can run. Never
  /// downloads; never reads Settings.
  static func resolve(
    _ attempt: MeetingAttemptConfiguration, whisper: WhisperEngine?, cohere: CohereEngine? = nil,
    parakeetInstalled: @MainActor () async -> Bool,
    supports: (MeetingEngineChoice, String) -> Bool = engineSupports
  ) async -> MeetingEngineResolution? {
    var availability: [SpeechModelID: SpeechJobAdmission.MeetingModelAvailability] = [:]
    for model in SpeechModelID.allCases {
      switch model {
      case .parakeet:
        availability[model] = await parakeetInstalled() ? .installed : .notDownloaded
      case .whisper:
        // Whisper can run only when this build offers it, delivery is on and its model is
        // admitted.
        if let whisper {
          if !whisper.isDeliveryEnabled() {
            availability[model] = .deliveryDisabled
          } else {
            availability[model] = await whisper.modelPath() == nil ? .notDownloaded : .installed
          }
        }
      case .cohereLarge, .cohereSmall:
        if let cohere {
          if !cohere.isDeliveryEnabled(model) {
            availability[model] = .deliveryDisabled
          } else {
            availability[model] =
              await cohere.usablePath(model) == nil ? .notDownloaded : .installed
          }
        }
      }
    }
    switch SpeechJobAdmission.meetingModel(
      chosen: attempt.requestedEngine.modelID, language: attempt.languageIntent,
      availability: { availability[$0] ?? .modelUnavailable },
      knows: { supports(MeetingEngineChoice($0), $1) })
    {
    case .use(let model, let language):
      return MeetingEngineResolution(
        engine: MeetingEngineChoice(model), effectiveLanguage: language)
    case .fallback(let model, let reason, let language):
      return MeetingEngineResolution(
        engine: MeetingEngineChoice(model), fallbackReason: reason, effectiveLanguage: language)
    case .stop:
      return nil
    }
  }

  /// #3973 C3: whether `engine` can decode `code`: the engine's lockable languages
  /// (`LanguageLockOptions`).
  nonisolated static func engineSupports(_ engine: MeetingEngineChoice, _ code: String) -> Bool {
    LanguageLockOptions.knows(engine.modelID, code)
  }

  /// Readiness of the engine the shared pass borrows: the running one. Normally that is the
  /// picked engine, so the press path's readiness answers. When the picked engine is not
  /// installed its switch never applies, so the running engine is readied instead (#4052
  /// review). `switchRefused` is read after the press path, which refreshes the engine status
  /// from live settings, so a picker change the coordinator has not handled yet is seen.
  static func borrowedEngineReadiness(
    switchRefused: @MainActor () -> Bool,
    ensureSelected: @MainActor () async -> MeetingParakeetRoute.Readiness,
    readyRunning: @MainActor () async -> Bool
  ) async -> MeetingParakeetRoute.Readiness {
    let answer = await ensureSelected()
    guard answer == .notInstalled, switchRefused() else { return answer }
    return await readyRunning() ? .ready : .notReady
  }

  /// #4121: change rows arrive on the tap's queue; the emitter runs on the main actor. Never
  /// waits: the capture goes on whatever telemetry does.
  static func callSoundReportForwarder(
    _ emit: @escaping @MainActor (CallSoundChangeReport) -> Void
  ) -> MeetingRecorder.CallSoundReportHandler {
    { report in Task { @MainActor in emit(report) } }
  }

  /// #5742: runs the bounded Start calendar lookup and emits one privacy-safe diagnostic line.
  static func calendarAtStart(
    _ startedAt: Date, enabled: Bool, bound: Duration = .seconds(1),
    lane: MeetingCalendarLookup.Lane = .shared,
    read: @escaping @Sendable (Date) -> CalendarAccess.LookupResult = {
      CalendarAccess.eventSnapshotResult(at: $0)
    },
    log: @MainActor (String) -> Void
  ) async -> CalendarEventSnapshot? {
    let report =
      enabled
      ? await MeetingCalendarLookup.lookup(at: startedAt, bound: bound, lane: lane, read: read)
      : MeetingCalendarLookup.disabledReport()
    log(report.diagnosticLine)
    return report.result.snapshot
  }

  static func make(_ inputs: Inputs) -> MeetingCoordinator {
    let store = inputs.store
    // #4893: the meetings' own disk worker, so a slow meeting read never delays dictation
    // recovery or Setup on `VolumeSpaceCache.shared`.
    let meetingDisk = VolumeSpaceCache()
    let lane = MeetingLocalModelLane()
    let correctionAdmission = admission(lane: lane, dictationIdle: inputs.isDictationIdle)
    let coordinator = MeetingCoordinator(
      dependencies: MeetingCoordinator.Dependencies(
        store: store,
        makeRecorder: { [emit = inputs.emitCallSoundCapture] configuration, onSegment, onFailure in
          MeetingRecorder(
            configuration: configuration, onSegment: onSegment, onFailure: onFailure,
            onCallSoundReport: MeetingWiring.callSoundReportForwarder(emit))
        },
        makeJob: { makeJob(inputs, lane: lane, resolution: $0) },
        resolveEngine: {
          [whisper = inputs.whisper, cohere = inputs.cohere, parakeet = inputs.parakeet] in
          await resolve(
            $0, whisper: whisper, cohere: cohere, parakeetInstalled: parakeet.installed)
        },
        engineSupportsLanguage: { engineSupports($0, $1) },
        liveWords: inputs.liveWords,
        meetingLanguage: { [settings = inputs.settings] in settings.meetingLanguageMode },
        meetingTranscriptEngine: { [settings = inputs.settings] in
          settings.meetingTranscriptEngine
        },
        isEngineReady: {
          [whisper = inputs.whisper, cohere = inputs.cohere, parakeet = inputs.parakeet] engine in
          switch engine {
          case .parakeet: parakeet.installedNow()
          case .whisper: whisper?.isReadyForMenu() ?? false
          case .cohereLarge, .cohereSmall: cohere?.isReadyForMenu(engine.modelID) ?? false
          }
        },
        liveVocabulary: inputs.liveVocabulary,
        microphoneSelection: { [settings = inputs.settings] in
          let chosen = settings.preferredInputDeviceIDOverride
          return (chosen.isEmpty ? nil : chosen, settings.inputChannelByDeviceUID)
        },
        captureCallSound: { [settings = inputs.settings] in settings.meetingCaptureCallSound },
        microphoneAuthorized: { [permissions = inputs.permissions] in
          permissions.cachedMicrophoneAuthorized
        },
        settleDictationHold: { [otherAudioHold = inputs.otherAudioHold] in
          await otherAudioHold.meetingRecordingWillStart()
        },
        freeDiskBytes: { await meetingDisk.importantBytesAwaitingRefresh(at: store.root.path) },
        cachedFreeDiskBytes: { meetingDisk.importantBytes(at: store.root.path) },
        meetingCalendarAtStart: { [settings = inputs.settings, log = inputs.log] startedAt in
          await MeetingWiring.calendarAtStart(
            startedAt, enabled: settings.meetingUseCalendarForNames, log: log)
        },
        detectedStartWanted: inputs.detectedStartWanted,
        saveTranscript: {
          [transcriptCoordinator = inputs.transcriptCoordinator] transcript, naming in
          var savedRow = transcript
          let summary = try await transcriptCoordinator.saveAndShowDurably(
            transcript, naming: naming, didPublish: { savedRow = $0 })
          return (savedRow, summary)
        },
        settleTranscriptTiming: {
          [transcriptCoordinator = inputs.transcriptCoordinator] rowID, attemptID, sidecar in
          try await transcriptCoordinator.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: attemptID)
        },
        savePendingTranscriptTiming: {
          [transcriptCoordinator = inputs.transcriptCoordinator]
          meetingID, rowID, attemptID, sidecar in
          await transcriptCoordinator.journalPendingTiming(
            sidecar, forRowID: rowID, expectedAttemptID: attemptID, meetingID: meetingID,
            holdInFlightLock: true)
        },
        releasePendingTranscriptTimingLock: {
          [transcriptCoordinator = inputs.transcriptCoordinator] rowID, attemptID in
          await transcriptCoordinator.releasePendingTimingJournalLock(
            forRowID: rowID, expectedAttemptID: attemptID)
        },
        discardPendingTranscriptTiming: {
          [transcriptCoordinator = inputs.transcriptCoordinator] rowID, attemptID in
          await transcriptCoordinator.discardPendingTimingJournal(
            forRowID: rowID, expectedAttemptID: attemptID)
        },
        hasPendingTranscriptTimingJournal: {
          [transcriptCoordinator = inputs.transcriptCoordinator] rowID, attemptID in
          await transcriptCoordinator.hasPendingTimingJournal(for: rowID, attemptID: attemptID)
        },
        retryPendingTranscriptTiming: {
          [transcriptCoordinator = inputs.transcriptCoordinator] rowID in
          await transcriptCoordinator.retryPendingTimingSettlements(for: rowID)
        },
        correctTranscript: { row, lookups, canWrite, setWaiting in
          await correctFinishedTranscript(
            row, lookups: lookups, isAdmitted: correctionAdmission, wakes: inputs.dictationWakes,
            canWrite: canWrite, setWaiting: setWaiting,
            history: inputs.transcriptCoordinator, log: inputs.log)
        },
        durableHistoryRow: { [transcriptCoordinator = inputs.transcriptCoordinator] id in
          try await transcriptCoordinator.durableRow(id: id)
        },
        removeTranscriptRow: { [transcriptCoordinator = inputs.transcriptCoordinator] id in
          try await transcriptCoordinator.removeRow(id: id)
        },
        meetingRowIDs: { [transcriptCoordinator = inputs.transcriptCoordinator] meetingID in
          try await transcriptCoordinator.savedRowIDs(ofMeeting: meetingID)
        },
        emitEnded: { [log = inputs.log, emit = inputs.emitMeetingEnded] event in
          log("meeting ended outcome=\(event.outcome.rawValue)")
          emit(event)
        },
        log: inputs.log,
        workChanged: inputs.workChanged,
        isDictationIdle: inputs.isDictationIdle,
        callSources: inputs.callSources,
        talkerRules: { [refreshRules = inputs.refreshRules] in
          let selected = await RemoteRules.talker.current()
          // The day's downloads, never waited for: this recording keeps the rules read above.
          refreshRules()
          guard
            let bundled = TalkerRulesSnapshot.bundledURL.flatMap({ try? Data(contentsOf: $0) })
              .flatMap({ try? TalkerRulesSnapshot(validating: $0, origin: .bundled) })
          else { return nil }
          return (selected, bundled.rules)
        },
        // #4248, #4013 reading resilience §3.5: frozen at recording start, names on or off.
        muteRules: { await RemoteRules.mute.current() },
        // #4350: Zoom's own words, parsed on the store's worker queue, cached per Zoom install.
        zoomLabels: { await ZoomLabelsStore.shared.current() },
        // #4248: "Leave my voice out when I'm muted"; changes reach `muteFollowingChanged()`.
        muteFollowingEnabled: { [settings = inputs.settings] in settings.meetingFollowsCallMute },
        onPhaseChange: inputs.onPhaseChange,
        checkMicrophone: { [permissions = inputs.permissions] in
          await permissions.refreshMicrophoneStatusAsync(deadline: .now + .seconds(2))
        },
        isSetUp: { [settings = inputs.settings] in settings.meetingOnboardingComplete }))
    // #4079 / #3147 PR2: the owner's real outcome; History's caller reports a failure.
    inputs.transcriptCoordinator.deleteMeeting = { [weak coordinator] meetingID in
      await coordinator?.delete(meetingID: meetingID) ?? false
    }
    inputs.transcriptCoordinator.deleteMeetingAudio = { [weak coordinator] meetingID in
      await coordinator?.deleteAudioForHistory(meetingID: meetingID) ?? .failed
    }
    inputs.transcriptCoordinator.meetingRecords = { [weak coordinator] in
      coordinator?.meetings ?? []
    }
    inputs.transcriptCoordinator.meetingRecord = { [weak coordinator] id in
      coordinator?.record(id: id)
    }
    inputs.transcriptCoordinator.browser.meetingNotes = { [weak coordinator] meetingID in
      coordinator?.documents.notes(meetingID)
    }
    inputs.transcriptCoordinator.browser.meetingHistoryDrafts = { [weak coordinator] in
      coordinator?.documents.historyDrafts ?? [:]
    }
    inputs.transcriptCoordinator.browser.meetingInvited = { [weak coordinator] meetingID in
      coordinator?.documents.invitedSearchTerms(meetingID) ?? []
    }
    inputs.transcriptCoordinator.browser.meetingSummarySubtitle = { [weak coordinator] meetingID in
      coordinator?.documents.manifest(meetingID)?.summary?.subtitle
    }
    inputs.transcriptCoordinator.meetingPresenter.meetingInfo = { [weak coordinator] meetingID in
      historyInfo(coordinator, meetingID: meetingID)
    }
    inputs.transcriptCoordinator.isMeetingTimingJournalProtected = {
      [weak coordinator] meetingID, rowID, attemptID in
      coordinator?.isTimingJournalProtected(
        meetingID: meetingID, rowID: rowID, attemptID: attemptID)
        ?? true
    }
    inputs.transcriptCoordinator.meetingsWillBeDeletedWithAll = { [weak coordinator] ids in
      // No coordinator means no meeting can be marked: History then deletes nothing.
      await coordinator?.deleteForHistoryDeleteAll(meetingIDs: ids) ?? false
    }
    inputs.transcriptCoordinator.prepareMeetingSilenceForDeleteAll = { [weak coordinator] in
      await coordinator?.playbackPreflightForDeleteAll()
    }
    inputs.transcriptCoordinator.hasSilencingMeeting = { [weak coordinator] in
      coordinator?.hasSilencingMeeting() ?? false
    }
    coordinator.summaries = makeSummaries(inputs, coordinator: coordinator, lane: lane)
    coordinator.summaryReferences = makeSummaryReferences(inputs, coordinator: coordinator)
    coordinator.sendRules = makeSendRules(inputs, coordinator: coordinator)
    coordinator.noteSender = makeNoteSender(inputs, coordinator: coordinator)
    // #3147 PR4B: compacted meeting audio, in the background behind dictation and the shared
    // local model lane (started by launch recovery, stopped by Quit).
    coordinator.audioCompaction = MeetingAudioCompactionScheduler(
      coordinator: coordinator, compactor: MeetingAudioCompactor(),
      dependencies: .init(
        mayRun: { [isIdle = inputs.isDictationIdle, lane] in
          isIdle() && lane.asrUnits == 0 && !lane.summaryActive
        },
        wakes: inputs.dictationWakes, log: inputs.log))
    return coordinator
  }

  /// The summary owner (#3972 R39, R44, R50): the user's AI Polish provider and key, what
  /// History shows (echo hidden), and local calls only on the shared lane's turn.
  static func makeSummaries(
    _ inputs: Inputs, coordinator: MeetingCoordinator, lane: MeetingLocalModelLane
  ) -> MeetingSummaryOwner {
    let settings = inputs.settings
    let keychain = inputs.keychain
    let isIdle = inputs.isDictationIdle
    return MeetingSummaryOwner(
      dependencies: .init(
        isEnabled: { settings.meetingWriteSummary },
        customTemplates: { settings.meetingSummaryCustomTemplates },
        // #4287: the summary engine chosen on the Summaries tab, never dictation's.
        selection: { settings.meetingSummarySelection },
        cloudModelList: inputs.cloudModelList,
        prepare: {
          [egm = inputs.egmSummaryEngine] provider, model, cloudModelList in
          if provider == .egM {
            return egm?.prepare() ?? .failure(.notReady)
          }
          if provider == .egOne {
            return .failure(.notForSummaries)
          }
          return await MeetingSummaryProviders.prepare(
            provider: provider, model: model, cloudModelList: cloudModelList, keychain: keychain,
            openAIAuth: settings.openAIAuthMode)
        },
        visibleTranscript: {
          [weak coordinator, transcriptCoordinator = inputs.transcriptCoordinator] meetingID in
          // #4001 step 2b-C: the record, the row and the meeting facts are read live here;
          // the coordinator keeps the projection they make.
          // #3973 C2: only the committed generation's row: while a committed replacement is
          // not yet in History, the inputs are unknown (out of date, nothing written).
          guard let record = coordinator?.record(id: meetingID),
            let row = transcriptCoordinator.verifiedRowForDelivery(
              id: record.transcriptID, fetchIfNeeded: true),
            isCommittedRow(row, of: record),
            let text = transcriptCoordinator.meetingPresenter.summaryVisibleText(
              of: row, info: historyInfo(coordinator, meetingID: meetingID))
          else { return nil }
          return .init(
            text: text, speakerNames: row.speakerNames ?? [:],
            transcriptAttemptID: row.meetingTranscriptAttemptID)
        },
        hasNoWords: {
          [weak coordinator, transcriptCoordinator = inputs.transcriptCoordinator] meetingID in
          // #4148: the same live reads and projection; a missing record or row is not empty.
          guard let record = coordinator?.record(id: meetingID),
            let row = transcriptCoordinator.verifiedRowForDelivery(
              id: record.transcriptID, fetchIfNeeded: true),
            isCommittedRow(row, of: record)
          else { return false }
          return transcriptCoordinator.meetingPresenter.summaryHasNoWords(
            of: row, info: historyInfo(coordinator, meetingID: meetingID))
        },
        promptFacts: { [weak coordinator] meetingID in
          // #4286: the durable record's start, recorded length and call app, and the facts the
          // documents owner holds, plus optional self-identity context.
          guard let coordinator, let record = coordinator.record(id: meetingID) else { return nil }
          var facts = MeetingPromptFacts(
            startedAt: record.createdAt, recordedDurationMs: record.recordedDurationMs,
            callApp: record.callApp, context: coordinator.documents.context(meetingID))
          let configuredName = settings.meetingSummaryUserName.trimmingCharacters(
            in: .whitespacesAndNewlines)
          if !configuredName.isEmpty {
            facts.userName = String(configuredName.prefix(80))
          } else if facts.userName?.isEmpty != false {
            facts.userName = SettingsManager.autoDetectedUserFullName()
          }
          let configuredContext = settings.meetingSummaryUserContext.trimmingCharacters(
            in: .whitespacesAndNewlines)
          if !configuredContext.isEmpty {
            facts.userContext = String(configuredContext.prefix(160))
          }
          return facts
        },
        isLocalTurn: { [weak coordinator] _ in
          isIdle() && lane.asrUnits == 0 && !(coordinator?.hasFinalPassWork ?? false)
        },
        wakes: inputs.dictationWakes,
        emitFinished: inputs.emitSummaryFinished,
        log: inputs.log,
        presentLimit: inputs.presentSummaryLimit,
        assignTitle: { [weak coordinator] meetingID, title in
          await coordinator?.assignAITitle(meetingID: meetingID, title: title)
        },
        contentReady: { [weak coordinator] in coordinator?.noteSender?.contentReady($0) },
        referenceSources: {
          [weak coordinator, transcriptCoordinator = inputs.transcriptCoordinator] meetingID in
          referenceSources(coordinator, transcriptCoordinator, meetingID: meetingID)
        },
        saveReferences: { [weak coordinator] meetingID, document in
          await coordinator?.documents.saveSummaryReferences(meetingID, document) ?? false
        },
        artifactRevision: { provider in
          provider == .egM ? EGMSummaryEngine.artifactRevision : nil
        },
        isEGMWaitingForDownload: inputs.isEGMWaitingForDownload,
        readyMeetingIDs: { [weak coordinator] in
          coordinator?.readyMeetingIDsForSummaryResume() ?? []
        },
        beginTermination: { [egm = inputs.egmSummaryEngine] in
          egm?.beginTermination()
        },
        physicalMemoryBytes: inputs.summaryPhysicalMemoryBytes),
      documents: coordinator.documents, lane: lane)
  }

  /// #5652: what may go without a click, and the client that is suggested.
  static func makeSendRules(
    _ inputs: Inputs, coordinator: MeetingCoordinator
  ) -> MeetingSendRules {
    let settings = inputs.settings
    let permissions = inputs.permissions
    return MeetingSendRules(
      documents: coordinator.documents,
      dependencies: .init(
        setup: { [noteApps = inputs.noteApps] in
          noteApps.state == .ready ? noteApps.setup : nil
        },
        record: { [weak coordinator] in keptRecord(coordinator, $0) },
        meetings: { [weak coordinator] in coordinator?.meetings ?? [] },
        hasReadEveryMeeting: { [weak coordinator] in coordinator?.hasReadEveryMeeting ?? false },
        callLogVersion: { [weak coordinator] in coordinator?.callLogVersions[$0] ?? 0 },
        readCallNames: { [weak coordinator] in await coordinator?.callNames(meetingID: $0) },
        usesCalendar: { settings.meetingUseCalendarForNames },
        calendarAccess: { permissions.calendarStatus },
        readCalendarAccess: {
          if case .value = await permissions.refreshCalendarStatusAsync() { return true }
          return false
        },
        hasTranscript: {
          [weak coordinator, transcriptCoordinator = inputs.transcriptCoordinator] meetingID in
          hasPublishedWords(coordinator, transcriptCoordinator, meetingID: meetingID)
        },
        summaryHold: { [weak coordinator] in coordinator?.summaries?.noteHold($0) },
        isSummaryOutOfDate: { [weak coordinator] in
          coordinator?.summaries?.isOutOfDate($0) ?? true
        },
        lookAgain: { [weak coordinator] in coordinator?.noteSender?.look($0) },
        lookAtAll: { [weak coordinator] in coordinator?.noteSender?.lookAtWaiting() }))
  }

  /// #5652: the meeting, unless it is gone or being deleted.
  private static func keptRecord(_ coordinator: MeetingCoordinator?, _ meetingID: UUID)
    -> MeetingRecord?
  {
    guard let coordinator, let record = coordinator.record(id: meetingID),
      !record.deletionRequested, !coordinator.documents.isForgotten(meetingID)
    else { return nil }
    return record
  }

  /// #5652: whether the transcript that the meeting shows has words. Nil until its row is known
  /// and the final pass has ended, because the pass still corrects words in a published row.
  private static func hasPublishedWords(
    _ coordinator: MeetingCoordinator?, _ transcriptCoordinator: TranscriptCoordinator,
    meetingID: UUID
  ) -> Bool? {
    guard let coordinator, let record = coordinator.record(id: meetingID),
      coordinator.processing?.meetingID != meetingID,
      let row = committedRow(transcriptCoordinator, of: record)
    else { return nil }
    return !transcriptCoordinator.meetingPresenter.summaryHasNoWords(
      of: row, info: historyInfo(coordinator, meetingID: meetingID))
  }

  /// #5652: the saved row of the meeting's transcript. It is read from its file, which
  /// observation cannot see. The revision tells whoever keeps an answer that a row has changed.
  private static func committedRow(
    _ transcriptCoordinator: TranscriptCoordinator, of record: MeetingRecord
  ) -> Transcript? {
    _ = transcriptCoordinator.catalogSession?.revision
    guard
      let row = transcriptCoordinator.verifiedRowForDelivery(
        id: record.transcriptID, fetchIfNeeded: true), isCommittedRow(row, of: record)
    else { return nil }
    return row
  }

  /// #5652: sends a meeting's note to the apps in `noteDestinations`.
  static func makeNoteSender(
    _ inputs: Inputs, coordinator: MeetingCoordinator
  ) -> MeetingNoteSender {
    MeetingNoteSender(
      dependencies: .init(
        destinations: inputs.noteDestinations,
        setup: { [noteApps = inputs.noteApps] in
          noteApps.state == .ready ? noteApps.setup : nil
        },
        placeMadeAgain: { [noteApps = inputs.noteApps] gone, made in
          noteApps.save { $0.replace(gone, with: made) }
        },
        exists: { [weak coordinator] in keptRecord(coordinator, $0) != nil },
        source: {
          [weak coordinator, transcriptCoordinator = inputs.transcriptCoordinator] meetingID in
          noteSource(coordinator, transcriptCoordinator, meetingID: meetingID)
        },
        flushTyping: { [weak coordinator] in
          await coordinator?.documents.flushTyping($0) ?? false
        },
        decide: { [weak coordinator] meetingID, sent, forWriting in
          coordinator?.sendRules?.decision(for: meetingID, sent: sent, forWriting: forWriting)
            ?? .nothing
        },
        isUndecided: { [weak coordinator] in coordinator?.sendRules?.isUndecided($0) ?? false },
        automaticMeetings: { [weak coordinator] in coordinator?.sendRules?.automaticMeetings() },
        automaticEnds: { [weak coordinator] in coordinator?.sendRules?.automaticEnds($0) },
        refreshRules: { [weak coordinator] in
          await coordinator?.sendRules?.refreshCalendarAccess()
        },
        records: coordinator.noteRecords,
        show: inputs.showNote,
        showApp: { [show = inputs.showNote] app in
          let address: URL? =
            switch app {
            case .obsidian: URL(string: "obsidian://open")
            case .notion: URL(string: "notion://")
            case .appleNotes: URL(string: "notes://")
            }
          if let address { show(address, nil) }
        },
        watch: { [weak coordinator] onTrigger in
          MeetingNoteTriggers {
            onTrigger()
            // A new answer looks at the meetings once more.
            Task { await coordinator?.sendRules?.refreshCalendarAccess() }
          }
        },
        emit: inputs.emitNoteSent,
        log: inputs.log))
  }

  /// What the meeting page shows, for its note. Nil while the meeting is recorded or transcribed,
  /// and while its documents or its transcript are not known.
  static func noteSource(
    _ coordinator: MeetingCoordinator?, _ transcriptCoordinator: TranscriptCoordinator,
    meetingID: UUID
  ) -> MeetingNoteSource? {
    guard let coordinator, let record = coordinator.record(id: meetingID),
      !record.deletionRequested, coordinator.documents.loadState(meetingID) == .loaded
    else { return nil }
    var row: Transcript?
    switch record.state {
    case .failed where record.committedTranscriptGeneration == nil: break
    // After a failed "Transcribe again" the page still shows the earlier transcript.
    case .ready, .failed:
      row = committedRow(transcriptCoordinator, of: record)
      guard row != nil else { return nil }
    case .notesOnly: break
    case .recording, .stopping, .interrupted, .queued, .processing: return nil
    }
    let documents = coordinator.documents
    return MeetingNoteSourceBuilder.source(
      record: record, row: row, info: historyInfo(coordinator, meetingID: meetingID),
      context: documents.context(meetingID), summary: documents.summary(meetingID),
      ownNotes: documents.notes(meetingID))
  }

  /// #3147 PR4A (D5): the summary links' reader. It trusts a saved reference document only
  /// while it describes the summary shown now and the sources it names still read the same.
  static func makeSummaryReferences(
    _ inputs: Inputs, coordinator: MeetingCoordinator
  ) -> MeetingSummaryReferenceValidator {
    MeetingSummaryReferenceValidator(
      dependencies: .init(
        storedDocument: { [weak coordinator] in coordinator?.documents.summaryReferences($0) },
        savedSummary: { [weak coordinator] in coordinator?.documents.manifest($0)?.summary },
        shownSummary: { [weak coordinator] in coordinator?.documents.summary($0) },
        // No summary owner means nothing can be judged current: no links.
        isOutOfDate: { [weak coordinator] in coordinator?.summaries?.isOutOfDate($0) ?? true },
        sources: {
          [weak coordinator, transcriptCoordinator = inputs.transcriptCoordinator] meetingID in
          referenceSources(coordinator, transcriptCoordinator, meetingID: meetingID)
        }))
  }

  /// #3147 PR4A (D5): the meeting's visible turns (the committed row, echo hidden, gap lines as
  /// History shows them, the projection `summaryVisibleText` makes) and its non-empty note
  /// blocks. Nil when the committed row is not known. The summary owner compares the turns'
  /// plain text with the transcript it hashes, so a drift costs links, never text.
  @MainActor static func referenceSources(
    _ coordinator: MeetingCoordinator?, _ transcriptCoordinator: TranscriptCoordinator,
    meetingID: UUID
  ) -> MeetingSummaryReferenceSources? {
    guard let coordinator, let record = coordinator.record(id: meetingID),
      let row = transcriptCoordinator.verifiedRowForDelivery(
        id: record.transcriptID, fetchIfNeeded: true),
      isCommittedRow(row, of: record),
      let info = historyInfo(coordinator, meetingID: meetingID)?.matching(row)
    else { return nil }
    let turns = MeetingSummaryReferences.turnSources(
      text: row.text, turns: row.turns ?? [], speakerNames: row.speakerNames ?? [:],
      echoTurnIDs: info.echoTurnIDs, showEcho: false,
      line: { MeetingGapPresentation.localized($0, forms: .interface) })
    let notes = coordinator.documents.snapshot(for: meetingID).document.blocks
      .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      .map {
        MeetingSummaryNoteSource(blockID: $0.id, text: $0.text, promptText: $0.markdownLine)
      }
    return MeetingSummaryReferenceSources(turns: turns, notes: notes)
  }

  /// #3973 C2: whether `row` is `record`'s committed transcript generation, the only row a
  /// summary is written from or judged against.
  static func isCommittedRow(_ row: Transcript, of record: MeetingRecord) -> Bool {
    guard let committed = record.committedTranscriptGeneration else { return false }
    return row.meetingTranscriptGeneration == committed
  }

  /// When a final-pass unit may start: dictation first, then the lane's order (R50): it yields
  /// only to a running local summary call.
  static func admission(
    lane: MeetingLocalModelLane, dictationIdle: @escaping @MainActor () -> Bool
  ) -> @MainActor () -> Bool {
    { dictationIdle() && !lane.summaryCallRunning }
  }

  private static func correctFinishedTranscript(
    _ row: Transcript, lookups: WordCorrector.Lookups,
    isAdmitted: @escaping @MainActor () -> Bool, wakes: MeetingWakeSignal,
    canWrite: @escaping @MainActor () -> Bool, setWaiting: @escaping @MainActor (Bool) -> Void,
    history: TranscriptCoordinator, log: @MainActor (String) -> Void
  ) async {
    guard let turns = row.turns, !turns.isEmpty else { return }
    let budget = 180.0
    let deadline = ContinuousClock.now.advanced(by: .seconds(budget))
    let result = await withOffActorOrderedDeadline(seconds: budget) {
      await correctedTurns(
        turns, rawText: row.text, lookups: lookups, deadline: deadline,
        isAdmitted: isAdmitted, wakes: wakes, canWrite: canWrite, setWaiting: setWaiting)
    } onTimeout: {
    }
    guard canWrite() else { return }
    guard ContinuousClock.now < deadline else {
      log("meeting custom words skipped reason=deadline")
      return
    }
    guard let result = result ?? nil else { return }
    do {
      _ = try await history.applyMeetingWordCorrections(
        to: row, text: result.text, turns: result.turns,
        canWrite: { canWrite() && ContinuousClock.now < deadline },
        workerCanWrite: { ContinuousClock.now < deadline })
    } catch {
      log("meeting custom words update failed error=\(type(of: error))")
    }
  }

  /// Produces values only, so a turn still finishing after cancellation cannot publish anything.
  static func correctedTurns(
    _ turns: [Turn], rawText: String, lookups: WordCorrector.Lookups,
    deadline: ContinuousClock.Instant,
    isAdmitted: @escaping @MainActor () -> Bool, wakes: MeetingWakeSignal,
    canWrite: @escaping @MainActor () -> Bool, setWaiting: @escaping @MainActor (Bool) -> Void,
    now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
  ) async -> (text: String, turns: [Turn])? {
    let canContinue: @MainActor () -> Bool = {
      !Task.isCancelled && now() < deadline && canWrite()
    }
    func waitForAdmission() async -> Bool {
      guard canContinue() else { return false }
      if !isAdmitted() {
        setWaiting(true)
        await MeetingWorkAdmission.waitUntil({ !canContinue() || isAdmitted() }, wakes: wakes)
        guard canContinue() else { return false }
        setWaiting(false)
      }
      return true
    }
    var output: [Turn] = []
    var document: [String] = []
    var changed = false
    for turn in turns {
      guard await waitForAdmission() else { return nil }
      let (original, pieces) = await correctionPieces(for: turn, rawText: rawText)
      var updated = ""
      if let pieces {
        for (piece, gap) in zip(pieces.pieces, pieces.gaps) {
          guard await waitForAdmission() else { return nil }
          updated += await correctedPiece(piece, lookups: lookups)
          updated += gap
        }
      }
      if updated.isEmpty || updated.utf8.elementsEqual(original.utf8) {
        output.append(turn)
        document.append(original)
      } else {
        changed = true
        output.append(
          Turn(
            id: turn.id, speakerId: turn.speakerId, startMs: turn.startMs, endMs: turn.endMs,
            originalTextRange: turn.originalTextRange, processedText: updated,
            wasPolished: turn.wasPolished, granularity: turn.granularity))
        document.append(updated)
      }
    }
    guard changed, canContinue() else { return nil }
    return (document.joined(separator: "\n\n"), output)
  }

  @concurrent
  private static func correctionPieces(for turn: Turn, rawText: String) async
    -> (String, FileImportDocumentMath.Pieces?)
  {
    let original = TranscriptDocumentPresenter.slice(rawText, turn.originalTextRange)
    guard !MeetingGapPresentation.containsGap(original) else { return (original, nil) }
    return (
      original,
      FileImportDocumentMath.cleanupPieces(turns: [turn], rawText: rawText, maximumWords: 30)
    )
  }

  @concurrent
  private static func correctedPiece(_ piece: String, lookups: WordCorrector.Lookups) async
    -> String
  {
    let result = WordCorrector().correct(piece, using: lookups)
    return result.replacements.isEmpty ? piece : result.corrected
  }

  /// History's meeting facts, from the coordinator's in-memory durable copy (observable): the
  /// committed transcript generation's, plus the previous generation's while a committed one is
  /// not yet published (`MeetingHistoryInfo.paired(with:previous:)`, #3973 C2).
  static func historyInfo(_ coordinator: MeetingCoordinator?, meetingID: UUID)
    -> MeetingHistoryInfo?
  {
    MeetingHistoryInfo.paired(
      with: coordinator?.record(id: meetingID), previous: coordinator?.historyPrevious(meetingID))
  }

  /// The final pass's job. It decodes through the route of its resolved engine (#4052, #3973 C3,
  /// #5414), whole runs at a time.
  static func makeJob(
    _ inputs: Inputs, lane: MeetingLocalModelLane,
    resolution: MeetingEngineResolution = MeetingEngineResolution(engine: .parakeet)
  ) -> MeetingTranscriptionJob {
    let isDeliveryEnabled = inputs.isDeliveryEnabled
    let engine = MeetingParakeetEngine(
      offlineModeAdmission: inputs.offlineModeAdmission, makeBackend: inputs.makeMeetingBackend,
      isModelSourceUsable: isDeliveryEnabled)
    let analyze = inputs.analyzeSpeakers
    let neuralAvailable = inputs.neuralSpeakersAvailable
    let neuralProbe = inputs.analyzeNeuralSpeakers
    let log = inputs.log
    let claim = MeetingModelClaim(gate: inputs.modelUseGate, resolve: inputs.meetingSelection)
    let isIdle = admission(lane: lane, dictationIdle: inputs.isDictationIdle)
    let wakes = inputs.dictationWakes
    let pressure = inputs.memoryPressure
    let workChanged = inputs.workChanged
    let forwardedNeural: MeetingSpeakerSelection.Probe?
    if let neuralProbe {
      forwardedNeural = { request in
        let analysis = await neuralProbe(request)
        await MainActor.run { workChanged() }
        return analysis
      }
    } else {
      forwardedNeural = nil
    }
    let shared = inputs.sharedEngine
    func whisperRoute(_ whisper: WhisperEngine) -> MeetingFinalEngineRoute {
      MeetingWhisperRoute(
        dependencies: .init(
          isAdmitted: isIdle,
          isDictationIdle: inputs.isDictationIdle,
          isSwitchSettled: shared.isSwitchSettled,
          activeBackend: shared.activeBackend,
          wakes: wakes,
          admission: shared.admission,
          ensureDictationReady: shared.ensureReady,
          modelPath: { whisper.isDeliveryEnabled() ? await whisper.modelPath() : nil },
          modelIdentity: whisper.modelIdentity,
          transcribeShared: whisper.transcribeShared,
          disarmEngineTimers: shared.disarmEngineTimers,
          rearmEngineTimers: shared.rearmEngineTimers,
          ownLoad: whisper.ownLoad,
          ownTranscribe: whisper.ownTranscribe,
          ownUnload: whisper.ownUnload,
          ownResidencyEnded: workChanged,
          log: inputs.log))
    }
    func cohereRoute(_ cohere: CohereEngine) -> MeetingFinalEngineRoute {
      MeetingCohereRoute(
        model: resolution.engine.modelID,
        dependencies: .init(
          isAdmitted: isIdle,
          isDictationIdle: inputs.isDictationIdle,
          isSwitchSettled: shared.isSwitchSettled,
          activeModel: cohere.activeModel,
          wakes: wakes,
          admission: shared.admission,
          ensureDictationReady: shared.ensureReady,
          modelPath: cohere.usablePath,
          modelIdentity: cohere.modelIdentity,
          transcribeShared: cohere.transcribeShared,
          disarmEngineTimers: shared.disarmEngineTimers,
          rearmEngineTimers: shared.rearmEngineTimers,
          ownLoad: cohere.ownLoad,
          ownTranscribe: cohere.ownTranscribe,
          ownUnload: cohere.ownUnload,
          ownResidencyEnded: workChanged,
          log: inputs.log))
    }
    func parakeetRoute() -> MeetingFinalEngineRoute {
      MeetingParakeetRoute(
        dependencies: .init(
          isAdmitted: isIdle,
          isDictationIdle: inputs.isDictationIdle,
          isSwitchSettled: shared.isSwitchSettled,
          activeBackend: shared.activeBackend,
          wakes: wakes,
          admission: shared.admission,
          ensureDictationReady: shared.ensureReady,
          isModelSourceUsable: isDeliveryEnabled,
          isModelLoaded: shared.isModelLoaded,
          isLoadOrUnloadInFlight: shared.isLoadOrUnloadInFlight,
          publishedSelection: shared.publishedSelection,
          transcribeShared: shared.transcribe,
          disarmEngineTimers: shared.disarmEngineTimers,
          rearmEngineTimers: shared.rearmEngineTimers,
          recoveryRecheck: shared.recoveryRecheck,
          sharedClaim: MeetingModelClaim(
            gate: inputs.modelUseGate, resolve: { shared.publishedSelection() }),
          ownClaim: claim,
          ownLoad: { selection in try await engine.load(selection: selection) },
          ownTranscribe: { samples, language in
            try await engine.transcribe(samples: samples, language: language)
          },
          ownUnload: { await engine.unload() },
          ownWaitForAvailability: { try await engine.waitUntilOfflineModeAvailable() },
          ownResidencyEnded: workChanged,
          log: inputs.log))
    }
    // `resolve` never picks an engine this build was given no input for. If one arrived anyway,
    // `isModelSourceUsable` below is false for it, so the pass fails before any decode.
    let route: MeetingFinalEngineRoute =
      switch resolution.engine {
      case .parakeet: parakeetRoute()
      case .whisper: inputs.whisper.map(whisperRoute) ?? parakeetRoute()
      case .cohereLarge, .cohereSmall: inputs.cohere.map(cohereRoute) ?? parakeetRoute()
      }
    var configuration = MeetingTranscriptionJob.Configuration()
    configuration.cutsPieces = false
    let job = MeetingTranscriptionJob(
      dependencies: .init(
        isDictationIdle: isIdle,
        waitUntilDictationIdle: { await MeetingWorkAdmission.waitUntil(isIdle, wakes: wakes) },
        beginModelUse: { try await route.acquire() },
        endModelUse: {
          await route.endModelUse()
          workChanged()
        },
        loadEngine: { try await route.loadEngine() },
        transcribe: { samples, language in
          try await route.transcribe(samples, language: language)
        },
        unloadEngine: { await route.unloadEngine() },
        analyzeSpeakers: { audio in
          await analyzeSpeakers(audio, analyze: analyze, workChanged: workChanged)
        },
        // Only the meeting's own Parakeet throws this (offline-mode contention); the shared
        // route waits inside `acquire()` and never surfaces it. #3973 C3: a Whisper or Cohere
        // load that gave way to dictation is the same: wait, then load again.
        isTemporaryEngineContention: {
          $0 is MeetingEngineYield || MeetingParakeetEngine.isTemporaryContention($0)
        },
        waitForEngineAvailability: { try await route.waitForEngineAvailability() },
        isModelSourceUsable: { [whisper = inputs.whisper, cohere = inputs.cohere] in
          switch resolution.engine {
          case .parakeet: isDeliveryEnabled()
          case .whisper: whisper?.isDeliveryEnabled() ?? false
          case .cohereLarge, .cohereSmall:
            cohere?.isDeliveryEnabled(resolution.engine.modelID) ?? false
          }
        },
        engineIdentity: { route.engineIdentity },
        isMemoryPressureElevated: { pressure.isElevated },
        waitUntilMemoryNormal: { await pressure.waitUntilNormal() },
        // Every unit, teardown included, holds the lane from its admission to its physical end.
        unitStarted: { lane.asrBegan() },
        unitEnded: { lane.asrEnded() },
        passStarted: { meetingID, seconds in
          route.beginPass(meetingID: meetingID, meetingSeconds: seconds)
        },
        isOwnModelResident: { route.isOwnModelResident },
        resolution: resolution,
        neuralSpeakersAvailable: neuralAvailable,
        analyzeNeuralSpeakers: forwardedNeural,
        speakerSelectionObserved: { observation in
          let route = observation.reason == .selected ? "offline" : "legacy"
          log(
            "MEETING_SPEAKER_SELECTION route=\(route) reason=\(observation.reason.rawValue) legacy_count=\(observation.legacyCount) offline_count=\(observation.offlineCount ?? -1) low_count=\(observation.lowCount ?? -1) elapsed_seconds=\(observation.elapsedSeconds) offline_counted=\(observation.offlineCounted ?? -1) low_counted=\(observation.lowCounted ?? -1)"
          )
        }),
      configuration: configuration)
    // The route's dictation waits show the job's "Paused while you dictate".
    route.onWaitingForDictation = { [weak job] waiting in job?.onWaitingForDictation?(waiting) }
    return job
  }

  /// Speaker analysis of one track; the speaker unit was an activation blocker and has ended.
  private nonisolated static func analyzeSpeakers(
    _ audio: MeetingTrackAudio,
    analyze: @Sendable (MeetingTrackAudio) async -> MeetingSpeakerAnalysis,
    workChanged: @escaping @MainActor () -> Void
  ) async -> MeetingSpeakerAnalysis {
    let analysis = await analyze(audio)
    await MainActor.run { workChanged() }
    return analysis
  }
}

/// A meeting's hold on one installed model (#3972 R26, C4a item 15): the selection resolved
/// from the cache, the gate's use of its install directory, and a re-resolve under that use so
/// the engine loads exactly what the gate protects.
@MainActor
final class MeetingModelClaim {
  private let gate: MeetingModelUseGate
  private let resolve: @MainActor () async -> ParakeetModelSelection?
  private var held: (key: String, selection: ParakeetModelSelection)?
  /// Resolve attempts that changed under the gate before one held; bounded so a selection
  /// that never settles fails the unit instead of spinning.
  static let maxAttempts = 3

  init(
    gate: MeetingModelUseGate, resolve: @escaping @MainActor () async -> ParakeetModelSelection?
  ) {
    self.gate = gate
    self.resolve = resolve
  }

  var selection: ParakeetModelSelection? { held?.selection }

  /// Model and revision of the held selection, for checkpoint identity. Nil when the revision
  /// is unknown, so pieces from an unnamed model are never reused.
  var engineIdentity: String? {
    guard let selection = held?.selection, let revision = selection.revision else { return nil }
    return "\(selection.model.rawValue):\(revision)"
  }

  /// Holds a use of the selected install. Throws `CancellationError` when cancelled (nothing is
  /// then held) and `MeetingWiringError` when no model is installed or the selection keeps
  /// changing.
  func acquire() async throws {
    guard held == nil else { return }
    for _ in 0..<Self.maxAttempts {
      try Task.checkCancellation()
      guard let first = await resolve() else { throw MeetingWiringError.noInstalledModel }
      let key = MeetingModelUseGate.key(forInstallDirectory: first.directory)
      try await gate.beginUse(key)
      // Held from here: every exit below either keeps it in `held` or ends it.
      let current = await resolve()
      if Task.isCancelled {
        await gate.endUse(key)
        throw CancellationError()
      }
      guard let current else {
        await gate.endUse(key)
        throw MeetingWiringError.noInstalledModel
      }
      if current == first {
        held = (key, current)
        return
      }
      await gate.endUse(key)
    }
    throw MeetingWiringError.selectionUnstable
  }

  /// Ends the held use, after the engine unloaded. Repeatable.
  func release() async {
    guard let held else { return }
    self.held = nil
    await gate.endUse(held.key)
  }
}

enum MeetingWiringError: Error, Equatable {
  /// No installed Parakeet model the meeting may load from the cache.
  case noInstalledModel
  /// The engine was asked to load without a held model claim.
  case noModelClaim
  /// The selected install changed under the gate on every attempt.
  case selectionUnstable
}
