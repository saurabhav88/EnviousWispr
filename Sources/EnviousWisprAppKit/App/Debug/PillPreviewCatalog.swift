#if DEBUG
  import AppKit
  import EnviousWisprCore
  import EnviousWisprLLM
  import EnviousWisprPipeline
  import EnviousWisprServices
  import Foundation

  // The sample table behind Settings > Diagnostics > Pill Preview (#3736).
  //
  // This file owns two things and nothing else: what a SAMPLE of each pill looks like as a
  // `PillRequest`, and which kinds may be previewed at all. The look, the timing and the
  // admission rules stay with `PillCatalog`, the reducer and the director, because a preview
  // is a normal request sent through the same door a real pill uses.

  /// Every top-level `PillRequest` kind. The exhaustive switch in
  /// `PillPreviewCatalog.kind(of:)` has no `default`, so adding a `PillRequest` case fails the
  /// build until it is classified here.
  enum PillPreviewKind: CaseIterable, Hashable {
    case recording
    case processing
    case clipboardFallback
    case remoteClipboardFallback
    case screenSharingClipboardNotice
    case warning
    case error
    case meetingSummaryLimit
    case advisory
    case interruption
    case cachingModel
    case engineReady
    case recoverySucceeded
    case importStatus
    case accessibilityNotice
    case recoveryNotice
    case languageChip
    case bluetoothAwareness
    case parakeetUpgrade
    case polishDownloadComplete
    case polishSetupCard
    case remoteDesktopDiscovery
    case starParty
    case escapeRecovery
    case correctionLearned
    case correctionLearnedSaveError
    case retainedClipboardFallback
  }

  enum PillPreviewPolicy: Equatable {
    case playable
    /// The request carries a live effect a sample callback cannot make inert.
    case excluded(PillPreviewExclusion)
  }

  /// What a sample callback tells the controller. The text is shown in the Diagnostics status
  /// line; nothing else happens, which is what makes every sample button inert.
  typealias PillPreviewNote = @MainActor (String) -> Void

  /// One playable row in the drop-down.
  @MainActor
  struct PillPreviewEntry: Identifiable {
    let id: String
    let kind: PillPreviewKind
    let group: String
    let title: String
    let make: (@escaping PillPreviewNote) -> PillRequest
  }

  /// A row that is deliberately NOT playable, with the reason shown to the developer.
  struct PillPreviewExclusion: Equatable {
    let title: String
    let reason: String
  }

  @MainActor
  enum PillPreviewCatalog {

    // MARK: - Coverage guarantees

    /// Build-time guarantee: a new `PillRequest` case does not compile until it is named here.
    static func kind(of request: PillRequest) -> PillPreviewKind {
      switch request {
      case .recording: return .recording
      case .processing: return .processing
      case .clipboardFallback: return .clipboardFallback
      case .remoteClipboardFallback: return .remoteClipboardFallback
      case .screenSharingClipboardNotice: return .screenSharingClipboardNotice
      case .warning: return .warning
      case .error: return .error
      case .meetingSummaryLimit: return .meetingSummaryLimit
      case .advisory: return .advisory
      case .interruption: return .interruption
      case .cachingModel: return .cachingModel
      case .engineReady: return .engineReady
      case .recoverySucceeded: return .recoverySucceeded
      case .importStatus: return .importStatus
      case .accessibilityNotice, .accessibilityNoticeUntranslated: return .accessibilityNotice
      case .recoveryNotice: return .recoveryNotice
      case .languageChip: return .languageChip
      case .bluetoothAwareness: return .bluetoothAwareness
      case .parakeetUpgrade: return .parakeetUpgrade
      case .polishDownloadComplete: return .polishDownloadComplete
      case .polishSetupCard: return .polishSetupCard
      case .remoteDesktopDiscovery: return .remoteDesktopDiscovery
      case .starParty: return .starParty
      case .escapeRecovery: return .escapeRecovery
      case .correctionLearned: return .correctionLearned
      case .correctionLearnedSaveError: return .correctionLearnedSaveError
      // #5005: the same late notice content, with the translation warning's words.
      case .retainedClipboardFallback, .retainedTranslationWarning:
        return .retainedClipboardFallback
      }
    }

    /// Whether a kind may be previewed. Exhaustive with no `default`, so a new kind forces a
    /// decision here as well.
    static func policy(for kind: PillPreviewKind) -> PillPreviewPolicy {
      switch kind {
      case .recording:
        return .excluded(
          PillPreviewExclusion(
            title: "Recording pill",
            reason:
              "Showing it starts a real Live Preview session. Use a real dictation to see it."))
      case .accessibilityNotice:
        return .excluded(
          PillPreviewExclusion(
            title: "Accessibility notice",
            reason:
              "Showing it uses up the once-per-session Accessibility prompt, and its Grant button asks macOS for permission."
          ))
      case .processing, .clipboardFallback, .remoteClipboardFallback,
        .screenSharingClipboardNotice, .warning, .error,
        .meetingSummaryLimit, .advisory,
        .interruption,
        .cachingModel, .engineReady, .recoverySucceeded, .importStatus, .recoveryNotice,
        .languageChip, .bluetoothAwareness, .parakeetUpgrade, .polishDownloadComplete,
        .polishSetupCard, .remoteDesktopDiscovery, .starParty,
        .escapeRecovery, .correctionLearned, .correctionLearnedSaveError,
        .retainedClipboardFallback:
        return .playable
      }
    }

    /// Variants of a playable kind that are still not playable.
    static let excludedVariants: [PillPreviewExclusion] = [
      PillPreviewExclusion(
        title: "Error: permission denied",
        reason: "Its Open Settings button calls a live microphone permission handler."),
      PillPreviewExclusion(
        title: "Learned word Undo results (Undone, Couldn't undo)",
        reason: "They only appear after a real Undo press, as a change to the pill on screen."),
      PillPreviewExclusion(
        title: "Notices inside a recording pill",
        reason: "They need a live recording pill to appear inside."),
    ]

    /// Everything the Diagnostics page lists as not previewable, kinds first.
    static var exclusions: [PillPreviewExclusion] {
      let kinds: [PillPreviewExclusion] = PillPreviewKind.allCases.compactMap { kind in
        guard case .excluded(let exclusion) = policy(for: kind) else { return nil }
        return exclusion
      }
      return kinds + excludedVariants
    }

    // MARK: - Rows

    /// Group names in drop-down order.
    static let groupOrder = [
      "Undo pills", "Cards and chips", "AI polish setup", "Notices", "Warnings", "Errors",
      "Advisories", "Interruptions",
    ]

    /// The names of every `RecordingWarningReason` case, by exhaustive switch. The enum is not
    /// `CaseIterable` (its cases carry values), so this is where a new case is forced into view.
    static func warningCaseName(_ reason: RecordingWarningReason) -> String {
      switch reason {
      case .modelNotDownloaded: return "modelNotDownloaded"
      case .modelRequiresExplicitRetry: return "modelRequiresExplicitRetry"
      case .polishFailed: return "polishFailed"
      case .translationFailed: return "translationFailed"
      case .clipboardPolishFailed: return "clipboardPolishFailed"
      case .historySaveFailed: return "historySaveFailed"
      case .escapeRecoveryUnavailable: return "escapeRecoveryUnavailable"
      case .salvagedBeginning: return "salvagedBeginning"
      case .interruptedTail: return "interruptedTail"
      case .sharedEngineBusy: return "sharedEngineBusy"
      case .dictationOffDuringMeeting: return "dictationOffDuringMeeting"
      }
    }

    /// Every warning case name a complete table must cover.
    static let allWarningCaseNames: Set<String> = [
      "modelNotDownloaded", "modelRequiresExplicitRetry", "polishFailed", "historySaveFailed",
      "clipboardPolishFailed", "translationFailed", "escapeRecoveryUnavailable",
      "salvagedBeginning", "interruptedTail", "sharedEngineBusy", "dictationOffDuringMeeting",
    ]

    /// Sample warning reasons. Fake data only.
    private static let warningSamples: [RecordingWarningReason] =
      backends.map { .modelNotDownloaded(engineLabel: $0.displayName) }
      + [.modelRequiresExplicitRetry(engineLabel: ASRBackendType.parakeet.displayName), .polishFailed]
      + historyClasses.map { .historySaveFailed(reason: $0.userMessage) }
      + [
        .translationFailed(message: PolishNotice.translationFailureText),
        .clipboardPolishFailed(copied: true, reason: "The model did not answer in time."),
        .escapeRecoveryUnavailable,
        .salvagedBeginning,
        .interruptedTail(disclosure: .deviceRemoved, alsoTrimmedLead: false),
        .interruptedTail(disclosure: .deviceRemoved, alsoTrimmedLead: true),
        .interruptedTail(disclosure: .otherInterruption, alsoTrimmedLead: false),
        .interruptedTail(disclosure: .otherInterruption, alsoTrimmedLead: true),
        .dictationOffDuringMeeting,
      ]

    /// Every speech engine whose name appears in a pill sentence.
    static let backends: [ASRBackendType] = [.parakeet, .whisper, .cohere]

    /// Exhaustive, so a new engine is forced into `backends`.
    static func backendCaseName(_ backend: ASRBackendType) -> String {
      switch backend {
      case .parakeet: return "parakeet"
      case .whisper: return "whisper"
      case .cohere: return "cohere"
      }
    }

    /// Every history-save failure class; each has its own sentence. `HistorySaveErrorClass` is
    /// not `CaseIterable`, so `historyClassName` forces a new case into view.
    static let historyClasses: [HistorySaveErrorClass] = [
      .fullDisk, .permissionDenied, .readOnly, .unknown,
    ]

    static func historyClassName(_ value: HistorySaveErrorClass) -> String {
      switch value {
      case .fullDisk: return "fullDisk"
      case .permissionDenied: return "permissionDenied"
      case .readOnly: return "readOnly"
      case .unknown: return "unknown"
      }
    }

    static func disclosureName(_ value: CompletionInterruptionDisclosure) -> String {
      switch value {
      case .deviceRemoved: return "deviceRemoved"
      case .otherInterruption: return "otherInterruption"
      }
    }

    /// The names of every `PolishSetupProblem` case, by exhaustive switch. The enum carries
    /// values, so it cannot be `CaseIterable`; this is where a new case is forced into view.
    static func polishProblemCaseName(_ problem: PolishSetupProblem) -> String {
      switch problem {
      case .cloudKeyMissing: return "cloudKeyMissing"
      case .cloudKeyRejected: return "cloudKeyRejected"
      case .chatGPTSignInNeeded: return "chatGPTSignInNeeded"
      case .chatGPTSignedOut: return "chatGPTSignedOut"
      case .ollamaNotInstalled: return "ollamaNotInstalled"
      case .ollamaNotRunning: return "ollamaNotRunning"
      case .ollamaNoModel: return "ollamaNoModel"
      case .ollamaModelNotInstalled: return "ollamaModelNotInstalled"
      case .localEngineNotDownloaded: return "localEngineNotDownloaded"
      case .localEngineDownloadPaused: return "localEngineDownloadPaused"
      case .localEngineUpdatePaused: return "localEngineUpdatePaused"
      case .localEngineFailed: return "localEngineFailed"
      case .localEngineDownloading: return "localEngineDownloading"
      case .localEngineVerifying: return "localEngineVerifying"
      case .appleUnavailable: return "appleUnavailable"
      case .appleModelNotReady: return "appleModelNotReady"
      case .localEngineStoppedOutside: return "localEngineStoppedOutside"
      case .cloudNoModel: return "cloudNoModel"
      case .cloudModelUnavailable: return "cloudModelUnavailable"
      }
    }

    static let allPolishProblemCaseNames: Set<String> = [
      "cloudKeyMissing", "cloudKeyRejected", "chatGPTSignInNeeded", "chatGPTSignedOut",
      "ollamaNotInstalled", "ollamaNotRunning",
      "ollamaNoModel", "ollamaModelNotInstalled", "localEngineNotDownloaded",
      "localEngineDownloadPaused", "localEngineUpdatePaused", "localEngineFailed",
      "localEngineDownloading", "localEngineVerifying", "appleUnavailable", "appleModelNotReady",
      "localEngineStoppedOutside", "cloudNoModel", "cloudModelUnavailable",
    ]

    /// The setup-card problems real routing can produce, each with a distinct sentence: cloud
    /// problems for the three cloud providers, local-engine problems for the two local
    /// engines, the four Ollama problems and the Apple buckets. Other provider pairings are
    /// not reachable in the app, so they get no row.
    /// Each row is drawn from the production card model: the problem's own card, or for the
    /// #3988 repeat notice the outside-stop card in its `.escalated` variant.
    static let polishSetupSamples:
      [(id: String, problem: PolishSetupProblem, model: PolishSetupCardModel)] = {
      var samples: [(String, PolishSetupProblem)] = [
        ("chatGPTSignInNeeded", .chatGPTSignInNeeded),
        ("chatGPTSignedOut", .chatGPTSignedOut),
        ("ollamaNotInstalled", .ollamaNotInstalled),
        ("ollamaNotRunning", .ollamaNotRunning),
        ("ollamaNoModel", .ollamaNoModel),
        ("ollamaModelNotInstalled", .ollamaModelNotInstalled),
        ("appleDisabled", .appleUnavailable(.appleIntelligenceDisabled)),
        ("appleUnavailable", .appleUnavailable(.unsupportedOS)),
        ("appleModelNotReady", .appleModelNotReady),
        // #3988: the notice names no engine, so the engine changes no text; the memory level
        // does. One row per sentence.
        (
          "localEngineStoppedOutside.generic",
          .localEngineStoppedOutside(
            .egOne, OutsideStopContext(provider: .egOne, generation: 1, memoryPressure: .normal))
        ),
        (
          "localEngineStoppedOutside.lowMemory",
          .localEngineStoppedOutside(
            .s1Mini,
            OutsideStopContext(provider: .s1Mini, generation: 1, memoryPressure: .critical))
        ),
      ]
      for provider in [LLMProvider.openAI, .gemini, .claude] {
        samples.append(("cloudKeyMissing.\(provider.rawValue)", .cloudKeyMissing(provider)))
        samples.append(("cloudKeyRejected.\(provider.rawValue)", .cloudKeyRejected(provider)))
        samples.append(("cloudNoModel.\(provider.rawValue)", .cloudNoModel(provider)))
      }
      samples.append(
        ("cloudModelUnavailable.openAI", .cloudModelUnavailable(.openAI, "gpt-4o-mini")))
      for provider in [LLMProvider.egOne, .s1Mini] {
        let name = provider.rawValue
        samples += [
          ("localEngineNotDownloaded.\(name)", .localEngineNotDownloaded(provider)),
          ("localEngineDownloadPaused.\(name)", .localEngineDownloadPaused(provider)),
          ("localEngineUpdatePaused.\(name)", .localEngineUpdatePaused(provider)),
          ("localEngineFailed.\(name)", .localEngineFailed(provider)),
          ("localEngineDownloading.\(name)", .localEngineDownloading(provider)),
          ("localEngineVerifying.\(name)", .localEngineVerifying(provider)),
        ]
      }
      var rows = samples.map { (id: $0.0, problem: $0.1, model: PolishSetupCardModel(problem: $0.1)) }
      // #1454: the switched-off Apple card reads differently on macOS 26 (the master switch:
      // System Settings plus Pick another model) and 27 (Pick another model only). Both rows are
      // pinned to their OS, so the preview never depends on the Mac that draws it.
      rows = rows.map { row in
        guard row.id == "appleDisabled" else { return row }
        return (id: row.id, problem: row.problem,
          model: PolishSetupCardModel(problem: row.problem, osMajor: 26))
      }
      rows.append(
        (
          id: "appleDisabled.macOS27", problem: .appleUnavailable(.appleIntelligenceDisabled),
          model: PolishSetupCardModel(
            problem: .appleUnavailable(.appleIntelligenceDisabled), osMajor: 27)
        ))
      // #3988: the repeat notice names the engine, so engine and memory level each change its
      // text: four sentences, each with Choose engine and OK.
      for provider in [LLMProvider.egOne, .s1Mini] {
        for (label, pressure) in [
          ("generic", OutsideStopContext.MemoryPressure.normal), ("lowMemory", .critical),
        ] {
          let stop = OutsideStopContext(provider: provider, generation: 2, memoryPressure: pressure)
          rows.append(
            (
              id: "localEngineStoppedOutside.escalated.\(provider.rawValue).\(label)",
              problem: .localEngineStoppedOutside(provider, stop),
              model: PolishSetupCardModel(outsideStop: stop, variant: .escalated)
            ))
        }
      }
      return rows
    }()

    private static let interruptionReasons: [TerminalNoticeReason] = [
      .deviceRemoved, .engineLost, .unknownInterruption,
    ]

    private static func row(
      _ id: String, _ kind: PillPreviewKind, _ group: String, _ title: String,
      make: @escaping (@escaping PillPreviewNote) -> PillRequest
    ) -> PillPreviewEntry {
      PillPreviewEntry(id: id, kind: kind, group: group, title: title, make: make)
    }

    /// Every playable row. Samples use fresh fake IDs and obviously fake text, never real data.
    static let all: [PillPreviewEntry] = {
      var rows: [PillPreviewEntry] = []

      // Undo pills.
      for kind in [LearnedCorrectionPillModel.Kind.added, .updated] {
        let name = kind == .added ? "added" : "updated"
        rows.append(
          row(
            "learned.\(name)", .correctionLearned, "Undo pills",
            "Learned word Undo (\(name))"
          ) { note in
            let model = LearnedCorrectionPillModel(
              id: UUID(), wordID: UUID(), canonical: "Preview word", kind: kind)
            return .correctionLearned(
              model: model,
              isStillWanted: { true },
              onUndo: { note("Undo pressed (preview only, no word was changed)") },
              onEnded: { note("Preview ended") })
          })
      }
      rows.append(
        row("escape.undo", .escapeRecovery, "Undo pills", "Dictation Undo (Escape Recovery)") {
          note in
          let facts = InsertionTakeFacts(
            snippetFired: false, lockedLanguageCode: nil, engineDetectsLanguage: false,
            engineReportedLanguage: nil, protectedSpellings: [])
          let payload = CancelUndoPayload(
            transcriptID: UUID(), targetApp: nil, targetElement: nil, targetWindow: nil,
            takeFacts: facts)
          return .escapeRecovery(
            payload: payload,
            onPaste: { _ in note("Paste pressed (preview only, nothing was pasted)") })
        })
      rows.append(
        row(
          "learned.saveError", .correctionLearnedSaveError, "Undo pills",
          "Learned word save error"
        ) { _ in
          .correctionLearnedSaveError(
            LearnedCorrectionSaveError(canonical: "Preview word", reason: .vocabularyWriteFailed))
        })

      // Cards and chips.
      rows.append(
        row("meetingSummaryLimit", .meetingSummaryLimit, "Cards and chips", "Meeting summary limit") {
          note in
          .meetingSummaryLimit(
            provider: .egOne, isStillWanted: { true },
            onChooseEngine: { note("Choose engine pressed (preview only)") })
        })
      rows.append(
        row(
          "remoteDesktopDiscovery", .remoteDesktopDiscovery, "Cards and chips",
          "Remote desktop discovery"
        ) { note in
          .remoteDesktopDiscovery(
            model: RemoteDesktopDiscoveryCardModel(appName: "Citrix Viewer"),
            isStillWanted: { true },
            onOpenSettings: { note("Open Settings pressed (preview only)") },
            onDontShowAgain: { note("Don't show again pressed (preview only)") },
            onExpire: { note("Preview ended") })
        })
      rows.append(
        row("starParty", .starParty, "Cards and chips", "Star card (without confetti)") { note in
          .starParty(
            model: StarPartyCardModel(
              words: 1240,
              animates: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion),
            isStillWanted: { true },
            onStar: { note("Star on GitHub pressed (preview only)") },
            onNoThanks: { note("No thanks pressed (preview only)") })
        })
      rows.append(
        row("chip.ask", .languageChip, "Cards and chips", "Language chip (ask to lock)") { note in
          .languageChip(
            payload: LanguageChipPayload(
              lang: "es", displayName: "Spanish", state: .askToLock, generation: 1),
            onLock: { note("Lock pressed (preview only)") },
            onDismiss: { note("Dismiss pressed (preview only)") },
            onExpire: { note("Preview ended") })
        })
      rows.append(
        row("chip.educate", .languageChip, "Cards and chips", "Language chip (settings hint)") {
          note in
          .languageChip(
            payload: LanguageChipPayload(
              lang: "fr", displayName: "French", state: .educateAboutSettings, generation: 1),
            onLock: { note("Lock pressed (preview only)") },
            onDismiss: { note("Dismiss pressed (preview only)") },
            onExpire: { note("Preview ended") })
        })
      rows.append(
        row("bluetooth", .bluetoothAwareness, "Cards and chips", "Bluetooth awareness card") {
          note in
          .bluetoothAwareness(
            onAcknowledge: { note("Got it pressed (preview only)") },
            onClose: { note("Close pressed (preview only)") },
            onOpenSettings: { note("Adjust settings pressed (preview only)") })
        })
      for sample in polishSetupSamples {
        rows.append(
          row(
            "polishSetup.\(sample.id)", .polishSetupCard, "AI polish setup",
            "AI polish setup: \(sample.id)"
          ) { note in
            // Each button names itself; a preview never answers a real card or opens Settings.
            .polishSetupCard(
              model: sample.model,
              onFinishSetup: { note("\(sample.model.primaryLabel ?? "") pressed (preview only)") },
              onNotNow: { note("\(sample.model.dismissLabel) pressed (preview only)") },
              onChooseModel: {
                note("\(sample.model.secondaryLabel ?? "") pressed (preview only)")
              })
          })
      }
      rows.append(
        row("recoveryNotice", .recoveryNotice, "Cards and chips", "Crash recovery notice") {
          note in
          .recoveryNotice(.preview { note("Discard pressed (preview only)") })
        })

      // Notices.
      let phases: [(name: String, phase: ProcessingPhase)] = [
        ("transcribing", .transcribing), ("polishing", .polishing),
        ("transcribingMaxDurationReached", .transcribingMaxDurationReached),
        ("loadingModel", .loadingModel(engineLabel: "Parakeet")),
      ]
      for (name, phase) in phases {
        rows.append(
          row(
            "processing.\(name)", .processing, "Notices", "Processing: \(name)"
          ) { _ in .processing(phase: phase) })
      }
      rows.append(
        row("clipboardFallback", .clipboardFallback, "Notices", "Copied to clipboard") { _ in
          .clipboardFallback
        })
      rows.append(
        row(
          "remoteClipboardFallback", .remoteClipboardFallback, "Notices",
          "Copied to clipboard (remote desktop)"
        ) { _ in .remoteClipboardFallback })
      rows.append(
        row(
          "screenSharingClipboardOff", .screenSharingClipboardNotice, "Notices",
          "Screen Sharing: Shared Clipboard off"
        ) { _ in .screenSharingClipboardNotice(verifiedOff: true) })
      rows.append(
        row(
          "screenSharingClipboardUnreadable", .screenSharingClipboardNotice, "Notices",
          "Screen Sharing: Shared Clipboard unreadable"
        ) { _ in .screenSharingClipboardNotice(verifiedOff: false) })
      rows.append(
        row(
          "retainedClipboard", .retainedClipboardFallback, "Notices",
          "Copied to clipboard (kept words)"
        ) { _ in .retainedClipboardFallback(takeID: "preview-take", isStillWanted: { true }) })
      for backend in backends {
        rows.append(
          row(
            "cachingModel.\(backendCaseName(backend))", .cachingModel, "Notices",
            "Warming up \(backend.displayName)"
          ) { _ in .cachingModel(engineLabel: backend.displayName) })
      }
      rows.append(
        row("engineReady", .engineReady, "Notices", "Engine ready") { _ in .engineReady })
      rows.append(
        row("recoverySucceeded", .recoverySucceeded, "Notices", "Recovery succeeded") { _ in
          .recoverySucceeded
        })
      rows.append(
        row("importStatus", .importStatus, "Notices", "Import status") { _ in
          .importStatus(message: "Importing 3 files")
        })
      let upgradePhases: [(String, ParakeetUpgradePillModel.Phase)] = [
        ("downloading.start", .downloading(fraction: 0.0)),
        ("downloading", .downloading(fraction: 0.4)),
        ("downloading.end", .downloading(fraction: 1.0)),
        ("installing", .installing),
        ("ready", .ready),
      ]
      for (name, phase) in upgradePhases {
        rows.append(
          row(
            "parakeetUpgrade.\(name)", .parakeetUpgrade, "Notices", "Parakeet upgrade (\(name))"
          ) { _ in
            .parakeetUpgrade(ParakeetUpgradePillModel(phase: phase), isStillWanted: { true })
          })
      }
      rows.append(
        row(
          "polishDownloadComplete", .polishDownloadComplete, "Notices",
          "AI polish download complete"
        ) { _ in
          .polishDownloadComplete(
            PolishDownloadPillModel(modelName: "EG-1 Mini"), isStillWanted: { true })
        })

      // Warnings.
      for (index, reason) in warningSamples.enumerated() {
        let name = warningCaseName(reason)
        rows.append(
          row(
            "warning.\(index).\(name)", .warning, "Warnings",
            "Warning: \(name), \(String(DictationNarrator.copy(for: reason).prefix(44)))"
          ) { _ in .warning(reason: reason) })
      }
      for holder in SharedEngineHolder.allCases {
        rows.append(
          row(
            "warning.sharedEngineBusy.\(holder.rawValue)", .warning, "Warnings",
            "Warning: sharedEngineBusy (\(holder.rawValue))"
          ) { _ in .warning(reason: .sharedEngineBusy(holder: holder)) })
      }

      // Errors. Permission denied is an exclusion, see `excludedVariants`.
      for reason in TerminalNoticeReason.allCases where reason != .permissionDenied {
        rows.append(
          row("error.\(reason.rawValue)", .error, "Errors", "Error: \(reason.rawValue)") { _ in
            .error(reason: reason)
          })
      }

      // Advisories. A nil hint makes the director look up the live input device (a read only).
      for reason in TerminalAdvisoryReason.allCases {
        rows.append(
          row(
            "advisory.\(reason)", .advisory, "Advisories", "Advisory: \(reason)"
          ) { _ in .advisory(reason: reason) })
      }
      rows.append(
        row(
          "advisory.zeroSignal.hint", .advisory, "Advisories",
          "Advisory: zeroSignal (with device name)"
        ) { _ in
          .advisory(
            reason: .zeroSignal, hint: MultiInputAdvisoryHint(deviceName: "Preview Interface"))
        })

      // Interruptions.
      for reason in interruptionReasons {
        rows.append(
          row(
            "interruption.\(reason.rawValue)", .interruption, "Interruptions",
            "Interruption: \(reason.rawValue)"
          ) { _ in .interruption(reason: reason) })
      }

      return rows
    }()

    /// The rows in drop-down order: by group, then in table order within a group.
    static var orderedGroups: [(group: String, entries: [PillPreviewEntry])] {
      groupOrder.map { group in (group, all.filter { $0.group == group }) }
    }
  }
#endif
