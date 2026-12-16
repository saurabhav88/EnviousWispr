import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// The first-run Setup screens, in order (#4528 plan §3.3).
enum OnboardingStep: String, Codable, CaseIterable, Sendable {
  case welcome, language, speechPick, speechCompare, polishIntro, polishPick, polishSeeAll
  case downloads, permissions, key, gettingReady, practice, film, done
}

/// What the person chose so far. Choices only: no keys, transcripts, grants or readiness.
struct OnboardingChoices: Codable, Equatable, Sendable {
  var languageMode: LanguageMode?
  /// #5414: the speech MODEL. Checkpoints written before #5414 stored the engine family
  /// ("parakeet", "whisper"), which are the same raw values, so they still open.
  var speech: SpeechModelID?
  /// A Setup rules polish id ("eg1.mini", "s1mini", "appleIntelligence"), "cloud" for a provider
  /// key, or `OnboardingChoices.polishOff` after Skip AI polish.
  var polish: String?
  var cloudProvider: LLMProvider?
  var cloudModel: String?

  static let polishOff = "off"
  static let polishCloud = "cloud"

  /// #4845: a polish pick served by a `LocalPolishRuntime` download (the EG-1 sizes and S1-mini),
  /// the only picks Skip ahead can defer and the only picks whose choice starts a download. One
  /// mapping owner: `OnboardingDownloads.localModel(forPolish:)` over `SetupRules.registeredPolish`.
  static func isRuntimeDownloadedPolish(_ id: String) -> Bool {
    OnboardingDownloads.localModel(forPolish: id) != nil
  }
}

extension OnboardingChoices {
  private enum CodingKeys: String, CodingKey {
    case languageMode, speech, polish, cloudProvider, cloudModel
  }

  /// #5414: the speech value is read through `SpeechModelID(stored:)`, so an older stored family
  /// spelling opens as its model and an unknown value reads as no pick (the recommendation then
  /// applies) instead of failing the whole checkpoint.
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    languageMode = try c.decodeIfPresent(LanguageMode.self, forKey: .languageMode)
    speech = try c.decodeIfPresent(String.self, forKey: .speech).flatMap(SpeechModelID.init(stored:))
    polish = try c.decodeIfPresent(String.self, forKey: .polish)
    cloudProvider = try c.decodeIfPresent(LLMProvider.self, forKey: .cloudProvider)
    cloudModel = try c.decodeIfPresent(String.self, forKey: .cloudModel)
  }
}

/// Readiness facts for ONE selection, measured by C2's live owners (delivery, warm engine,
/// polish runtime, AFM availability, key check, permissions). A fact for another selection is
/// ignored, so readiness can never be attributed to a previous choice (plan §3.4, T4).
struct OnboardingReadiness: Equatable, Sendable {
  var speech: SpeechModelID?
  var polish: String?
  /// For a cloud pick: the provider and model the key check passed for.
  var cloudProvider: LLMProvider?
  var cloudModel: String?
  var speechInstalled = false
  var engineWarm = false
  var polishReady = false
  /// The local polish model is installed but its owner reports a failed load (health red, or
  /// the DEBUG `polish-fail` fault). Distinct from loading, which is installed and not ready yet
  /// (plan M83).
  var polishFailed = false
  var microphoneGranted = false
  /// Accessibility is ready: allowed, and with the #4923 posting check on, allowed with Override.
  var accessibilityGranted = false
  /// #4923: allowed with Choose Apps, so the dictation key is blocked. Never ready.
  var accessibilityLimited = false
  /// #4923: allowed, and the posting answer for this grant has not arrived. Never ready; forward
  /// and completion moves past Permissions wait for it.
  var accessibilityChecking = false

  var permissionsGranted: Bool { microphoneGranted && accessibilityGranted }

  /// #4923: the one mapping from the owner's committed classification to the blocking facts.
  /// nil (not resolved yet) blocks with neither. Readiness (`accessibilityGranted`) is the
  /// caller's choice: the measure sets it, the cached seed leaves it for the next measure.
  mutating func setAccessibilityBlockingFacts(_ access: PermissionsService.AccessibilityAccess?) {
    accessibilityLimited = access == .limited
    accessibilityChecking = access == .pending
  }

  /// A new language or engine makes the old speech facts stale (plan §3.3.1). Grants stay.
  mutating func clearSpeech() {
    speech = nil
    speechInstalled = false
    engineWarm = false
  }

  /// A new polish pick makes the old polish facts stale.
  mutating func clearPolish() {
    polish = nil
    cloudProvider = nil
    cloudModel = nil
    polishReady = false
    polishFailed = false
  }
}

enum OnboardingPracticeOutcome: String, Codable, Equatable, Sendable {
  case succeeded, skipped
}

/// The recommendation a Setup visit holds (#4528 B2, plan M71): the picks and the rules version
/// they came from, captured from ONE recommendation read, so telemetry never pairs a pick with a
/// rules version that did not produce it. The AI polish cards and the Apple Intelligence state
/// they were ordered for come from that same read (D3a, plan M77), so the screen never re-ranks.
struct OnboardingRecommended: Equatable, Sendable {
  var speech: SpeechModelID = .parakeet
  var polish: String = "eg1.mini"
  var rulesVersion: String = ""
  /// The recommender's two AI polish cards, in screen order, with labels and preselection.
  var polishCards: [SetupRecommendation.PolishCard] = []
  /// What Setup may say about Apple Intelligence, as the cards were ordered for it.
  var appleIntelligence: AppleIntelligenceSetupState = .unavailable
}

/// The flow's whole state. Pure value; C2's coordinator owns the one live copy.
struct OnboardingFlowState: Equatable, Sendable {
  var step: OnboardingStep = .welcome
  var choices = OnboardingChoices()
  var readiness = OnboardingReadiness()
  var practiceOutcome: OnboardingPracticeOutcome?
  var downloadsReturn: OnboardingStep?
  var recoveringReadiness = false
  /// #4845: the exact polish pick the person chose Skip ahead for on Getting ready. While it
  /// matches the current pick, Practice runs with basic cleanup instead of waiting for that model
  /// (`isReadyForPractice`). Set only by `skipAheadAccepted`; cleared when the polish pick changes.
  var deferredPolish: String?
  /// #5414: Compare was opened from Downloads' full-disk card ("Choose another speech model").
  /// While set, Compare offers only models that fit, its Back returns to Downloads and a pick
  /// starts that model's download and returns to Downloads without asking about AI polish again.
  var choosingForSpace = false

  var canInspectDownloads: Bool {
    Self.downloadOrigins.contains(step)
  }

  static let downloadOrigins: Set<OnboardingStep> = [
    .polishIntro, .polishPick, .polishSeeAll, .permissions, .key, .gettingReady,
  ]

  static let recoverySteps: Set<OnboardingStep> = [
    .speechPick, .speechCompare, .polishPick, .polishSeeAll, .permissions,
  ]

  /// The recommendation's defaults, used when the person continues without choosing.
  var recommended = OnboardingRecommended()

  /// Ready for practice with the CURRENT selections (plan §3.4, D6).
  var isReadyForPractice: Bool {
    let r = readiness
    guard let speech = choices.speech, r.speech == speech, r.speechInstalled, r.engineWarm,
      r.permissionsGranted
    else { return false }
    let polish = choices.polish ?? OnboardingChoices.polishOff
    if polish == OnboardingChoices.polishOff { return true }
    // #4845: Skip ahead waives only the polish model's readiness, for the pick it was chosen for.
    if deferredPolish == polish, OnboardingChoices.isRuntimeDownloadedPolish(polish) { return true }
    guard r.polish == polish, r.polishReady else { return false }
    if polish == OnboardingChoices.polishCloud {
      return choices.cloudProvider != nil && r.cloudProvider == choices.cloudProvider
        && r.cloudModel == choices.cloudModel
    }
    return true
  }

  /// The legacy coarse state its readers keep using (plan §3.3.1 projection).
  var legacyState: OnboardingState {
    switch step {
    case .welcome, .language: .notStarted
    case .speechPick, .speechCompare, .polishIntro, .polishPick, .polishSeeAll, .downloads:
      .settingUp
    case .permissions, .key, .gettingReady, .practice, .film: .needsPermissions
    case .done: .completed
    }
  }
}

/// One vocabulary for Setup's buttons and the DEBUG door (plan §3.9).
enum OnboardingEvent: Equatable, Sendable {
  case next
  case back
  case chooseLanguage(LanguageMode)
  case compareSpeech
  case chooseSpeech(SpeechModelID)
  /// #5414: Downloads' "Choose another speech model" after a full disk: Compare in full-disk mode.
  case chooseAnotherSpeech
  case seeAllPolish
  case choosePolish(String)
  /// A cloud pick names its provider and model (polishSeeAll's cloud tab).
  case chooseCloud(LLMProvider, model: String)
  case skipPolish
  case turnPolishOn
  /// Getting ready's way past a polish model that cannot get ready: stores AI polish off. Speech
  /// and permission readiness are still required (plan M83).
  case continueWithoutPolish
  /// #4845: Getting ready's Skip ahead, sent only after the coordinator's dispatch checks passed.
  /// Grants the Practice bypass for the current runtime-downloaded polish pick; starts nothing.
  case skipAheadAccepted
  /// Getting ready's way back to Permissions when a grant was turned off (plan M83).
  case reviewPermissions
  case changeSpeech
  case changePolish
  case reviewCloudKey
  case returnToGettingReady
  case inspectDownloads
  case readinessChanged(OnboardingReadiness)
  case practiceSucceeded
  case skipPractice
  case filmFinished
  case skipFilm
}

/// Work C2 must do for a transition, in order. Narrow on purpose: the coordinator runs them.
enum OnboardingEffect: Equatable, Sendable {
  /// Write the checkpoint BEFORE presenting the new step.
  case persistCheckpoint
  case startSpeechDownload(SpeechModelID)
  case startPolishDownload(String)
  /// Record the practice outcome before completion.
  case recordPracticeOutcome(OnboardingPracticeOutcome)
  /// Write `onboardingState = .completed`, then completion telemetry.
  case markCompleted
}

struct OnboardingTransition: Equatable, Sendable {
  enum Outcome: Equatable, Sendable {
    case moved
    case noOp
    case refused(String)
  }

  var state: OnboardingFlowState
  var outcome: Outcome
  var effects: [OnboardingEffect]
}

/// The pure reducer (#4528 plan §3.3.1). Reads no hardware, setting, clock, credential or service.
enum OnboardingFlow {
  static func reduce(_ state: OnboardingFlowState, _ event: OnboardingEvent) -> OnboardingTransition
  {
    let t = reduceTable(state, event)
    // #4923: while Accessibility's answer is still on its way, nothing moves forward into the
    // steps after Permissions or completes Setup (Key's Next, Practice, the film, a Downloads or
    // recovery return). Moving back, and Macs without the posting check, are unchanged.
    if t.outcome == .moved, t.state.readiness.accessibilityChecking, Self.movesForwardPastPermissions(
      from: state.step, to: t.state.step)
    {
      return OnboardingTransition(
        state: state, outcome: .refused("accessibility is checking"), effects: [])
    }
    return t
  }

  /// #4923: a move to a later step that is after Permissions (or completes Setup).
  static func movesForwardPastPermissions(from: OnboardingStep, to: OnboardingStep) -> Bool {
    let order = OnboardingStep.allCases
    guard let a = order.firstIndex(of: from), let b = order.firstIndex(of: to), b > a else {
      return false
    }
    return pastPermissions.contains(to) || to == .done
  }

  private static func reduceTable(
    _ state: OnboardingFlowState, _ event: OnboardingEvent
  ) -> OnboardingTransition {
    var s = state
    func move(_ step: OnboardingStep, _ extra: [OnboardingEffect] = []) -> OnboardingTransition {
      s.step = step
      if step != .speechCompare { s.choosingForSpace = false }
      return OnboardingTransition(state: s, outcome: .moved, effects: [.persistCheckpoint] + extra)
    }
    func chooseSpeech(_ model: SpeechModelID) -> OnboardingTransition {
      if s.choices.speech != model { s.readiness.clearSpeech() }
      s.choices.speech = model
      if s.choosingForSpace {
        // Full-disk mode: back to Downloads; the polish pick already stands.
        s.choosingForSpace = false
        return move(.downloads, [.startSpeechDownload(model)])
      }
      return finishRecovery(or: .polishIntro, effects: [.startSpeechDownload(model)])
    }
    func choosePolish(_ id: String) -> OnboardingTransition {
      if s.choices.polish != id { s.readiness.clearPolish() }
      if s.deferredPolish != id { s.deferredPolish = nil }
      s.choices.polish = id
      s.choices.cloudProvider = nil
      s.choices.cloudModel = nil
      return finishRecovery(
        or: .downloads,
        effects: OnboardingChoices.isRuntimeDownloadedPolish(id) ? [.startPolishDownload(id)] : [])
    }
    func chooseCloud(_ provider: LLMProvider, _ model: String) -> OnboardingTransition {
      let same =
        s.choices.polish == OnboardingChoices.polishCloud && s.choices.cloudProvider == provider
        && s.choices.cloudModel == model
      if !same { s.readiness.clearPolish() }
      s.deferredPolish = nil
      s.choices.polish = OnboardingChoices.polishCloud
      s.choices.cloudProvider = provider
      s.choices.cloudModel = model
      return finishRecovery(or: .downloads)
    }
    func finishRecovery(
      or step: OnboardingStep, effects: [OnboardingEffect] = []
    ) -> OnboardingTransition {
      let recovering = s.recoveringReadiness
      s.recoveringReadiness = false
      return move(recovering ? .gettingReady : step, effects)
    }
    let noOp = OnboardingTransition(state: state, outcome: .noOp, effects: [])
    func refuse(_ why: String) -> OnboardingTransition {
      OnboardingTransition(state: state, outcome: .refused(why), effects: [])
    }

    if state.step == .done { return noOp }

    // Facts are recorded at any step; they move the flow only where the table says.
    if case .readinessChanged(let fact) = event {
      s.readiness = fact
      // #4923: a committed Choose Apps grant sends unfinished Setup back to Permissions, keeping
      // every choice and download. Routes that would skip Permissions are dropped.
      if fact.accessibilityLimited {
        let wentPast = Self.pastPermissions.contains(state.step)
          || (state.step == .downloads
            && state.downloadsReturn.map(Self.pastPermissions.contains) == true)
        let staleRoute =
          s.recoveringReadiness
          || s.downloadsReturn.map(Self.pastPermissions.contains) == true
        if wentPast || staleRoute {
          s.recoveringReadiness = false
          if s.downloadsReturn.map(Self.pastPermissions.contains) == true { s.downloadsReturn = nil }
          if wentPast { return move(.permissions) }
          return OnboardingTransition(state: s, outcome: .noOp, effects: [.persistCheckpoint])
        }
      }
      switch state.step {
      case .permissions where fact.permissionsGranted:
        return finishRecovery(or: .key)
      case .gettingReady where s.isReadyForPractice:
        return move(.practice)
      default:
        return OnboardingTransition(state: s, outcome: .noOp, effects: [])
      }
    }

    if event == .inspectDownloads, state.canInspectDownloads {
      s.downloadsReturn = state.step
      return move(.downloads)
    }
    if state.step == .downloads, let origin = state.downloadsReturn,
      event == .next || event == .back
    {
      s.downloadsReturn = nil
      return move(origin)
    }

    if event == .back {
      if state.step == .speechCompare, state.choosingForSpace {
        s.choosingForSpace = false
        return move(.downloads)
      }
      if state.recoveringReadiness,
        [.speechPick, .polishPick, .permissions].contains(state.step)
      {
        return finishRecovery(or: .gettingReady)
      }
      guard let previous = previousStep(state.step) else { return noOp }
      return move(previous)
    }

    switch (state.step, event) {
    case (.welcome, .next): return move(.language)

    case (.language, .chooseLanguage(let mode)):
      if s.choices.languageMode != mode { s.readiness.clearSpeech() }
      s.choices.languageMode = mode
      return OnboardingTransition(state: s, outcome: .noOp, effects: [.persistCheckpoint])
    case (.language, .next): return move(.speechPick)

    case (.speechPick, .compareSpeech): return move(.speechCompare)
    case (.speechPick, .chooseSpeech(let engine)), (.speechCompare, .chooseSpeech(let engine)):
      return chooseSpeech(engine)
    case (.speechPick, .next), (.speechCompare, .next):
      return chooseSpeech(s.choices.speech ?? s.recommended.speech)

    case (.polishIntro, .next): return move(.polishPick)

    case (.polishPick, .seeAllPolish): return move(.polishSeeAll)
    case (.polishPick, .choosePolish(OnboardingChoices.polishCloud)),
      (.polishSeeAll, .choosePolish(OnboardingChoices.polishCloud)):
      return refuse("a cloud pick names its provider and model")
    case (.polishPick, .choosePolish(let id)), (.polishSeeAll, .choosePolish(let id)):
      return choosePolish(id)
    case (.polishSeeAll, .chooseCloud(let provider, let model)):
      // Setup offers only the key-based cloud providers; Ollama stays in Settings (founder).
      guard SavedKeyPresence.cloudProviders.contains(provider) else {
        return refuse("Setup's cloud polish is OpenAI, Gemini or Claude")
      }
      return chooseCloud(provider, model)
    case (.polishPick, .next):
      // Continuing an existing cloud pick keeps its provider and model.
      if s.choices.polish == OnboardingChoices.polishCloud, let provider = s.choices.cloudProvider,
        let model = s.choices.cloudModel
      {
        return chooseCloud(provider, model)
      }
      return choosePolish(s.choices.polish ?? s.recommended.polish)
    case (.polishPick, .skipPolish), (.polishSeeAll, .skipPolish):
      if s.choices.polish != OnboardingChoices.polishOff { s.readiness.clearPolish() }
      s.deferredPolish = nil
      s.choices.polish = OnboardingChoices.polishOff
      s.choices.cloudProvider = nil
      s.choices.cloudModel = nil
      return finishRecovery(or: .downloads)

    case (.downloads, .turnPolishOn), (.downloads, .changePolish):
      s.downloadsReturn = nil
      return move(.polishPick)
    case (.downloads, .changeSpeech):
      s.downloadsReturn = nil
      return move(.speechPick)
    case (.downloads, .chooseAnotherSpeech):
      // Downloads' origin stays, so returning to Downloads keeps its way back.
      s.choosingForSpace = true
      return move(.speechCompare)
    case (.downloads, .next): return move(.permissions)

    case (.permissions, .next):
      guard s.readiness.permissionsGranted else {
        return refuse("microphone and accessibility are not both granted")
      }
      return finishRecovery(or: .key)

    case (.key, .next): return move(s.isReadyForPractice ? .practice : .gettingReady)
    case (.gettingReady, .next):
      return s.isReadyForPractice ? move(.practice) : refuse("not ready for practice")
    case (.gettingReady, .skipAheadAccepted):
      // #4845: the coordinator already re-checked the live offer; the reducer re-checks the facts
      // it owns, so a stale event can never open Practice for another pick or without speech.
      guard let polish = s.choices.polish, OnboardingChoices.isRuntimeDownloadedPolish(polish) else {
        return refuse("Skip ahead needs an AI polish model that downloads")
      }
      s.deferredPolish = polish
      guard s.isReadyForPractice else { return refuse("speech or permissions are not ready") }
      return move(.practice)
    case (.gettingReady, .continueWithoutPolish):
      if s.choices.polish != OnboardingChoices.polishOff { s.readiness.clearPolish() }
      s.deferredPolish = nil
      s.choices.polish = OnboardingChoices.polishOff
      s.choices.cloudProvider = nil
      s.choices.cloudModel = nil
      // Off needs no polish readiness; speech and both grants still decide. Staying on Getting
      // ready is a saved choice change, not a move (the language pick's shape).
      if s.isReadyForPractice { return move(.practice) }
      return OnboardingTransition(state: s, outcome: .noOp, effects: [.persistCheckpoint])
    case (.gettingReady, .reviewPermissions):
      s.recoveringReadiness = true
      return move(.permissions)
    case (.gettingReady, .changeSpeech):
      s.recoveringReadiness = true
      return move(.speechPick)
    case (.gettingReady, .changePolish):
      s.recoveringReadiness = true
      return move(.polishPick)
    case (.gettingReady, .reviewCloudKey):
      guard state.choices.polish == OnboardingChoices.polishCloud,
        let provider = state.choices.cloudProvider, SavedKeyPresence.cloudProviders.contains(provider)
      else { return noOp }
      s.recoveringReadiness = true
      return move(.polishSeeAll)
    case (.speechPick, .returnToGettingReady), (.speechCompare, .returnToGettingReady),
      (.polishPick, .returnToGettingReady), (.polishSeeAll, .returnToGettingReady),
      (.permissions, .returnToGettingReady):
      guard state.recoveringReadiness else { return noOp }
      return finishRecovery(or: .gettingReady)

    case (.practice, .practiceSucceeded):
      // A resumed Practice opens with empty readiness; a take only counts once the current
      // picks are ready again (plan §3.3.1, C2b).
      guard s.isReadyForPractice else { return refuse("not ready for practice") }
      s.practiceOutcome = .succeeded
      return move(.film, [.recordPracticeOutcome(.succeeded)])
    case (.practice, .skipPractice):
      // Founder 2026-11-13: skipping the take still plays the closing film, which ends Setup
      // as a take does (the old onboarding, and the mockup, closed Setup here).
      s.practiceOutcome = .skipped
      return move(.film, [.recordPracticeOutcome(.skipped)])
    case (.practice, .next):
      return refuse("practice ends with a take or Skip practice")

    case (.film, .filmFinished), (.film, .skipFilm): return move(.done, [.markCompleted])

    default: return noOp
    }
  }

  /// #4923: the unfinished steps after Permissions. A Choose Apps grant seen on one of them
  /// returns Setup to Permissions.
  static let pastPermissions: Set<OnboardingStep> = [.key, .gettingReady, .practice, .film]

  /// The step Back returns to; nil where Back does nothing.
  static func previousStep(_ step: OnboardingStep) -> OnboardingStep? {
    switch step {
    case .welcome, .film, .done: nil
    case .language: .welcome
    case .speechPick: .language
    case .speechCompare: .speechPick
    case .polishIntro: .speechPick
    case .polishPick: .polishIntro
    case .polishSeeAll: .polishPick
    case .downloads: .polishPick
    case .permissions: .downloads
    case .key: .permissions
    case .gettingReady: .key
    case .practice: .key
    }
  }
}
