import EnviousWisprCore
import EnviousWisprLLM
import Foundation

/// The words of the AI polish setup reminders (#3438, plan §17 C4 to C6): the menu bar line, the
/// History banner, the sidebar tag, and the short reasons the banner (and later the card) name.
/// One owner, so a reason reads the same on every surface.
enum PolishSetupSurfaceCopy {
  static var menuLine: String {
    String(
      localized: "Finish setting up AI polish",
      comment: "Menu bar menu: opens Settings on AI Polish, whose chosen model is not set up.")
  }

  static var sidebarTag: String {
    String(
      localized: "Set up",
      comment:
        "Settings sidebar: a small tag beside AI Polish when its chosen model is not set up. Keep it very short."
    )
  }

  static var sidebarTagSpoken: String {
    String(
      localized: "Needs setup",
      comment: "Settings sidebar, VoiceOver: AI Polish's chosen model is not set up.")
  }

  /// "AI polish isn't set up: <reason>." The banner owns the final full stop.
  static func banner(reason: String) -> String {
    String(
      localized: "AI polish isn't set up: \(reason).",
      comment:
        "History page banner. %@ is a short reason without a full stop, such as OpenAI needs an API key."
    )
  }

  // MARK: - #4721: the EnviousMeet summary engine, alone or with AI polish

  static var summaryMenuLine: String {
    String(
      localized: "Finish setting up meeting summaries",
      comment:
        "Menu bar menu: opens Settings on EnviousMeet Summaries, whose chosen engine is not set up.")
  }

  static var bothMenuLine: String {
    String(
      localized: "Finish setting up AI polish and meeting summaries",
      comment:
        "Menu bar menu: both AI polish and the EnviousMeet summary engine are not set up; opens AI Polish first."
    )
  }

  /// "Meeting summaries aren't set up: <reason>." The banner owns the final full stop.
  static func summaryBanner(reason: String) -> String {
    String(
      localized: "Meeting summaries aren't set up: \(reason).",
      comment:
        "History page banner about the EnviousMeet summary engine. %@ is a short reason without a full stop, such as Claude did not accept your API key."
    )
  }

  static var bothBanner: String {
    String(
      localized: "AI polish and meeting summaries both need attention.",
      comment:
        "History page banner: both the AI polish engine and the EnviousMeet summary engine are not set up."
    )
  }

  /// The menu line's words for what it is about.
  static func menuLine(_ subjects: PolishSetupWarningSubjects) -> String {
    switch (subjects.dictation, subjects.summary) {
    case (.some, .some): bothMenuLine
    case (nil, .some): summaryMenuLine
    case (.some, nil), (nil, nil): menuLine
    }
  }

  /// The banner's words for what it is about.
  static func banner(_ subjects: PolishSetupWarningSubjects) -> String {
    switch (subjects.dictation, subjects.summary) {
    case (.some, .some): return bothBanner
    case (nil, .some(let summary)):
      return summaryBanner(
        reason: shortReason(summary.problem, egOneSize: summary.egOneSize))
    case (.some(let dictation), nil):
      return banner(reason: shortReason(dictation.problem, egOneSize: dictation.egOneSize))
    case (nil, nil): return ""
    }
  }

  static var bannerClose: String {
    String(
      localized: "Close the AI polish setup notice",
      comment: "History page banner, VoiceOver and tooltip: the close button.")
  }

  // MARK: - The card after a dictation (plan §17 C3)

  static var cardTitle: String {
    String(
      localized: "Finish setting up AI polish",
      comment:
        "Card after a dictation whose AI polish did not run because its chosen model is not set up: the title."
    )
  }

  /// "<Short reason>. Pasted without AI polish." The reason starts the line, so its first
  /// letter is raised here (the fragments may start lower case after a colon elsewhere).
  static func cardLine(reason: String) -> String {
    let sentence = reason.prefix(1).uppercased() + reason.dropFirst()
    return String(
      localized: "\(sentence). Pasted without AI polish.",
      comment:
        "Card after a dictation: %@ is a short reason without a full stop, such as OpenAI needs an API key."
    )
  }

  /// #1454: the card's title when Apple Intelligence cannot run because macOS is older than 26.
  static var appleNeedsNewerMacTitle: String {
    String(
      localized: "Apple Intelligence needs macOS 26 or later",
      comment:
        "Card after a dictation on older macOS: title. Apple Intelligence is a product name; macOS is the system name.")
  }

  static var cardNotNow: String {
    String(
      localized: "Not now",
      comment: "Card after a dictation: closes the card and leaves the setup for later.")
  }

  /// #4473: the name a setup message gives a bundled engine. EG-1 with a known size is named by
  /// its size ("EG-1 Micro"), the same product name its card shows; every other engine, and an
  /// EG-1 whose size is unknown, keeps the provider's name.
  static func engineName(_ provider: LLMProvider, egOneSize: EGOneSize?) -> String {
    if provider == .egOne, let egOneSize { return EGOneSizeCardCopy.title(egOneSize) }
    return provider.displayName
  }

  @MainActor
  static func shortReason(for take: PolishTakeOutcome) -> String? {
    if let stop = PolishSetupMonitor.outsideStopMissed(take) {
      return shortReason(.localEngineStoppedOutside(stop.provider, stop))
    }

    let provider = take.context.provider
    let problem: PolishSetupProblem
    switch take.setupProblem {
    case .localNotDownloaded: problem = .localEngineNotDownloaded(provider)
    case .localDownloadPaused: problem = .localEngineDownloadPaused(provider)
    case .localUpdatePaused: problem = .localEngineUpdatePaused(provider)
    case .localDownloadFailed: problem = .localEngineFailed(provider)
    // #1454: a clipboard-only take gets no card, so its clipboard notice carries the reason. The
    // take's tag does not say which unavailable state; the generic sentence is true for all of
    // them (a not-ready take normally carries the runner's own notice text first).
    case .appleUnavailable: problem = .appleUnavailable(.deviceNotEligible)
    case .appleModelNotReady: problem = .appleModelNotReady
    default: return nil  // The runner supplies the reason for the remaining setup tags.
    }
    return banner(reason: shortReason(problem))
  }

  /// #5005 (Codex whole-diff round 8): the setup reason a failed translation's notice carries. A
  /// translate take always uses a cloud model, and `shortReason(for:)` leaves the cloud tags to
  /// the runner's notice, which the translation notice does not carry; this says them too, in the
  /// same delivery-neutral words. Every other tag reads as `shortReason(for:)`.
  @MainActor
  static func translationSetupReason(for take: PolishTakeOutcome) -> String? {
    let provider = take.context.provider
    let problem: PolishSetupProblem
    switch take.setupProblem {
    case .cloudKeyMissing:
      problem =
        take.context.openAIAuth == .chatGPTPlan ? .chatGPTSignInNeeded : .cloudKeyMissing(provider)
    case .cloudKeyRejected:
      problem =
        take.context.openAIAuth == .chatGPTPlan ? .chatGPTSignedOut : .cloudKeyRejected(provider)
    case .cloudNoModel: problem = .cloudNoModel(provider)
    case .cloudModelUnavailable: problem = .cloudModelUnavailable(provider, take.context.model)
    default: return shortReason(for: take)
    }
    return banner(reason: shortReason(problem))
  }

  /// The short reason: a fragment, no final punctuation, built from the problem itself (never
  /// from an error message).
  /// `egOneSize` is the size being set up when the problem is EG-1's.
  static func shortReason(_ problem: PolishSetupProblem, egOneSize: EGOneSize? = nil) -> String {
    switch problem {
    case .cloudKeyMissing(let provider):
      return String(
        localized: "\(provider.displayName) needs an API key",
        comment:
          "Short reason, no full stop: a cloud model has no saved API key. %@ is a provider name, such as OpenAI."
      )
    case .cloudKeyRejected(let provider):
      return String(
        localized: "\(provider.displayName) did not accept your API key",
        comment: "Short reason, no full stop. %@ is a provider name, such as OpenAI.")
    case .chatGPTSignInNeeded:
      return String(
        localized: "sign in with ChatGPT to use OpenAI",
        comment:
          "Short reason, no full stop, starts lower case after a colon. ChatGPT and OpenAI are names; keep them."
      )
    case .chatGPTSignedOut:
      return String(
        localized: "you were signed out of ChatGPT",
        comment:
          "Short reason, no full stop, starts lower case after a colon. ChatGPT is a product name; keep it."
      )
    case .ollamaNotInstalled:
      return String(
        localized: "Ollama is not installed",
        comment: "Short reason, no full stop. Ollama is a product name; keep it.")
    case .ollamaNotRunning:
      return String(
        localized: "Ollama is not running",
        comment: "Short reason, no full stop. Ollama is a product name; keep it.")
    case .ollamaNoModel:
      return String(
        localized: "Ollama needs a model",
        comment:
          "Short reason, no full stop: no model is chosen or Ollama has no installed models. Ollama is a product name; keep it."
      )
    case .ollamaModelNotInstalled:
      return String(
        localized: "the chosen Ollama model is not downloaded",
        comment:
          "Short reason, no full stop, starts lower case after a colon. Ollama is a product name; keep it."
      )
    case .localEngineNotDownloaded(let provider):
      return String(
        localized: "\(engineName(provider, egOneSize: egOneSize)) is not downloaded yet",
        comment: "Short reason, no full stop. %@ is a model name, such as EG-1 or EG-1 Micro.")
    case .localEngineDownloadPaused(let provider):
      return String(
        localized: "the \(engineName(provider, egOneSize: egOneSize)) download is paused",
        comment:
          "Short reason, no full stop, starts lower case after a colon. %@ is a model name, such as EG-1 or EG-1 Micro."
      )
    case .localEngineUpdatePaused(let provider):
      return String(
        localized: "the \(engineName(provider, egOneSize: egOneSize)) update is paused",
        comment:
          "Short reason, no full stop, starts lower case after a colon. %@ is a model name, such as EG-1 or EG-1 Micro."
      )
    case .localEngineFailed(let provider):
      return String(
        localized: "the \(engineName(provider, egOneSize: egOneSize)) download did not finish",
        comment:
          "Short reason, no full stop, starts lower case after a colon. %@ is a model name, such as EG-1 or EG-1 Micro."
      )
    case .localEngineDownloading(let provider):
      return String(
        localized: "\(engineName(provider, egOneSize: egOneSize)) is still downloading",
        comment: "Short reason, no full stop. %@ is a model name, such as EG-1 or EG-1 Micro.")
    case .localEngineVerifying(let provider):
      return String(
        localized: "\(engineName(provider, egOneSize: egOneSize)) is being checked",
        comment: "Short reason, no full stop. %@ is a model name, such as EG-1 or EG-1 Micro.")
    case .appleUnavailable(let reason):
      if reason == .appleIntelligenceDisabled {
        return AppleIntelligenceSetupCopy.current.title
      }
      return String(
        localized: "Apple Intelligence isn't available on this Mac",
        comment: "Short reason, no full stop. Apple Intelligence is a product name.")
    case .appleModelNotReady:
      return String(
        localized: "Apple Intelligence isn't ready yet",
        comment: "AI Polish, notice when leaving the page. Apple Intelligence is a product name.")
    case .cloudNoModel(let provider):
      return String(
        localized: "\(provider.displayName) needs a model",
        comment:
          "Short reason, no full stop: a cloud AI provider is chosen but no model is. %@ is a provider name, such as OpenAI."
      )
    case .cloudModelUnavailable(let provider, let model):
      return String(
        localized: "\(ModelDisplayName.name(for: model, provider: provider)) no longer works",
        comment:
          "Short reason, no full stop: the chosen cloud AI model stopped working. %@ is a model name, such as GPT-4o mini; keep it as is."
      )
    case .localEngineStoppedOutside(let provider, _):
      // Never shown by the setup surfaces (#3988 keeps this problem off them); here so the
      // switch stays exhaustive and any defensive reader gets true words.
      return String(
        localized: "\(provider.displayName) stopped and starts again on your next dictation",
        comment:
          "Short reason, no full stop: a local AI model was stopped outside the app and restarts on the next dictation. %@ is a model name, such as EG-1."
      )
    }
  }

  // MARK: - A cloud model to choose (#4353 D4, founder decision 4)

  /// The card's title for a cloud provider with no model.
  static func chooseModelTitle(_ provider: LLMProvider) -> String {
    String(
      localized: "Choose a model for \(provider.displayName).",
      comment:
        "Card after a dictation, title: a cloud AI provider is chosen but no model is. %@ is a provider name, such as OpenAI."
    )
  }

  /// The card's title for a chosen cloud model that stopped working.
  static func modelNoLongerWorksTitle(_ model: String, provider: LLMProvider) -> String {
    String(
      localized: "\(ModelDisplayName.name(for: model, provider: provider)) no longer works.",
      comment:
        "Card after a dictation, title: the chosen cloud AI model stopped working. %@ is a model name, such as GPT-4o mini; keep it as is."
    )
  }

  /// The one sentence a surface shows outside the card: what broke and what to do.
  static func modelNoLongerWorksNotice(_ model: String, provider: LLMProvider) -> String {
    CloudModelNoticeCopy.noLongerWorks(model, provider: provider)
  }

  /// The button that opens that screen's model menu.
  static var selectNewCloudModel: String {
    String(
      localized: "Select a new cloud model",
      comment: "Button: opens AI Polish with the model menu open, to pick another cloud AI model.")
  }

  /// The refresh button beside the model menu (a visible name; the Settings Map keeps its own
  /// title for the same control).
  static var refreshModels: String {
    String(
      localized: "Refresh models",
      comment: "AI Polish: button beside the model menu that reloads the list of models.")
  }

  /// The refresh button while the list loads.
  static var refreshingModels: String {
    String(
      localized: "Refreshing models…",
      comment: "AI Polish model menu: models are being loaded.")
  }

  /// The closed model field when a key is saved but no list is loaded.
  static var refreshToLoadModels: String {
    String(
      localized: "Refresh to load your models",
      comment:
        "AI Polish model picker, closed: the API key is saved and the model list is not loaded yet.")
  }

  /// Under the model row title: a key is saved, the list is empty.
  static var keySavedRefreshLine: String {
    String(
      localized: "Your key is saved. Refresh to see the models you can use.",
      comment:
        "AI Polish: the line under the Model row when an API key is saved and no models are loaded.")
  }

  /// The model field when nothing is chosen.
  static var chooseAModel: String {
    String(
      localized: "Choose a model",
      comment: "AI Polish model menu, closed: no cloud model is chosen yet.")
  }

  /// Under the model row after a key is saved and no model is chosen yet, in that screen's own
  /// words: what still happens there until a model is chosen (#4353 UAT).
  static func chooseModelGuidance(on surface: ProviderSetupSurface) -> String {
    switch surface {
    case .dictation:
      return String(
        localized: "Choose a model to turn on AI Polish. Dictation still works until you do.",
        comment:
          "AI Polish, under the model menu after an API key is saved and no model is chosen. AI Polish names a feature."
      )
    case .fileImport:
      return String(
        localized: "Choose a model to turn on AI Polish for files. Files are still transcribed until you do.",
        comment:
          "Transcribe a File, Polish step: under the model menu after an API key is saved and no model is chosen. AI Polish names a feature."
      )
    case .meetingSummary:
      return String(
        localized: "Choose a model to write meeting summaries.",
        comment:
          "EnviousMeet, Summaries tab: under the model menu after an API key is saved and no model is chosen."
      )
    }
  }

  /// Under the model row when live discovery confirmed the chosen model unavailable.
  static func modelUnavailableWithKey(_ model: String, provider: LLMProvider) -> String {
    String(
      localized: "\(ModelDisplayName.name(for: model, provider: provider)) is no longer available with your key. Choose another.",
      comment:
        "AI Polish, under the model menu: the chosen cloud AI model is not available for the saved API key. %@ is a model name, such as GPT-4o mini; keep it as is."
    )
  }

  /// The leave pop-up's reason for a cloud provider with no model.
  static func chooseProviderModel(_ provider: LLMProvider, _ scope: PolishSetupScope) -> String {
    switch scope {
    case .dictation:
      return String(
        localized: "Choose a \(provider.displayName) model to use AI polish.",
        comment: "AI Polish, leave pop-up reason. %@ is a provider name, such as OpenAI.")
    case .meetingSummary:
      return String(
        localized: "Choose a \(provider.displayName) model to write meeting summaries.",
        comment: "Meeting summaries, leave pop-up reason. %@ is a provider name, such as OpenAI.")
    }
  }

  // MARK: - A local model stopped outside the app (#3988)

  /// The first notice's title: what happened to the dictation, in plain words. No engine
  /// name; that is kept for the repeat notice.
  static var outsideStopTitle: String {
    String(
      localized: "AI polish skipped",
      comment:
        "Notice after a dictation, title: the local AI model was stopped outside the app, so this dictation was pasted without AI polish."
    )
  }

  /// The repeat notice's body (#3988, founder-approved 2026-10-23): it names the engine, keeps
  /// the memory sentence to warning or critical, suggests no particular engine, and says the
  /// notice is now quiet for 24 hours.
  static func outsideStopEscalation(_ stop: OutsideStopContext) -> String {
    let engine = stop.provider.displayName
    switch stop.memoryPressure {
    case .warning?, .critical?:
      return String(
        localized:
          "\(engine) stopped again. Your Mac was low on memory at the time. A lighter polish engine, or turning polish off, may work better on this Mac. We won't show this again for 24 hours.",
        comment:
          "Notice after a dictation, when the local AI model was stopped outside the app again within a day, while memory was low. %@ is a model name, such as EG-1."
      )
    case .normal?, nil:
      return String(
        localized:
          "\(engine) stopped again. A lighter polish engine, or turning polish off, may work better on this Mac. We won't show this again for 24 hours.",
        comment:
          "Notice after a dictation, when the local AI model was stopped outside the app again within a day. %@ is a model name, such as EG-1."
      )
    }
  }

  /// The repeat notice's button: opens AI Polish, where the person picks an engine.
  static var chooseEngine: String {
    String(
      localized: "Choose engine",
      comment: "Notice after a dictation, button: opens AI Polish settings to pick another engine."
    )
  }

  /// The one owner of the stopped-from-outside notice body. The memory sentence appears only
  /// when the app saw warning or critical memory pressure as it handled the stop: context,
  /// never a claimed cause, and never shown when the level is normal or unknown.
  static func outsideStopNotice(_ stop: OutsideStopContext) -> String {
    switch stop.memoryPressure {
    case .warning?, .critical?:
      return String(
        localized:
          "This dictation was pasted without AI polish. Your Mac was low on memory at the time. We'll try again automatically.",
        comment:
          "Notice after a dictation: the local AI model was stopped outside the app while memory was low, so this dictation was not polished. The app restarts the model by itself."
      )
    case .normal?, nil:
      return String(
        localized: "This dictation was pasted without AI polish. We'll try again automatically.",
        comment:
          "Notice after a dictation: the local AI model was stopped outside the app, so this dictation was not polished. The app restarts the model by itself."
      )
    }
  }
}
