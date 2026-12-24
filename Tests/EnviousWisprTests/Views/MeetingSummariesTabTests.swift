import EnviousWisprCore
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #4287: the EnviousMeet Summaries tab.
///
/// When these fail, the user sees the Summaries tab in the wrong place, offers S1-mini or lets
/// them pick EG-1 before it can summarize, or a pick that changes dictation's engine.
@MainActor
@Suite("EnviousMeet Summaries tab (#4287)", .tags(.productOutcome))
struct MeetingSummariesTabTests {
  @Test("the Summaries tab sits between Models and Call Apps")
  func tabOrder() {
    #expect(
      MeetingsTab.allCases == [.general, .models, .summaries, .callApps, .noteApps, .permissions])
    #expect(MeetingsTab.summaries.mapID == .meetingsTabSummaries)
    #expect(MeetingsTab.summaries.icon == "sparkles")
  }

  @Test("exactly six engines are offered, starting with EG-M and without EG-1 or S1-mini")
  func offeredEngines() {
    #expect(
      MeetingSummaryEngineChoices.providers.map(\.provider)
        == [.egM, .appleIntelligence, .ollama, .openAI, .gemini, .claude])
  }

  @Test("EG-M requires 16 GB+ memory while EG-1 and S1-mini remain retired (#4443)")
  func egMSelectableAndEGOneRetired() throws {
    let mem16GB: UInt64 = 16 * (1 << 30)
    let mem8GB: UInt64 = 8 * (1 << 30)
    #expect(MeetingSummaryEngineChoices.isSelectable(.egM, physicalMemoryBytes: mem16GB))
    #expect(!MeetingSummaryEngineChoices.isSelectable(.egM, physicalMemoryBytes: mem8GB))
    #expect(!MeetingSummaryEngineChoices.isSelectable(.egOne, physicalMemoryBytes: mem16GB))
    #expect(!MeetingSummaryEngineChoices.isSelectable(.s1Mini, physicalMemoryBytes: mem16GB))
    let egM = try #require(PolishRailCatalog.entry(for: .egM))
    #expect(
      MeetingSummaryEngineChoices.subtitle(for: egM, physicalMemoryBytes: mem16GB)
        == egM.group.heading)
    #expect(
      MeetingSummaryEngineChoices.subtitle(for: egM, physicalMemoryBytes: mem8GB)
        == String(localized: MeetingsCopy.engineRequires16GBMemory))
    for provider in [LLMProvider.appleIntelligence, .ollama, .openAI, .gemini, .claude] {
      #expect(
        MeetingSummaryEngineChoices.isSelectable(provider, physicalMemoryBytes: mem8GB),
        "\(provider)")
    }
  }

  @Test("an installed EG-1 offers Remove on every page, the Summaries tab included (#4328)")
  func removeOnEveryPage() {
    let installed = EGOneRowPresentation.forState(.installed(version: "1"), engine: "EG-1")
    #expect(LocalEngineStatusCard<EmptyView>.showsRemoveRow(installed))
    let missing = EGOneRowPresentation.forState(.notInstalled, engine: "EG-1")
    #expect(!LocalEngineStatusCard<EmptyView>.showsRemoveRow(missing), "nothing to remove")
  }

  @Test("the Summaries tab never activates EG-1; only dictation does (#4328, #4443)")
  func egOneActivationFollowsDictation() {
    #expect(ProviderSetupSurface.mayActivateEGOne(.dictation, dictationProvider: .openAI))
    #expect(!ProviderSetupSurface.mayActivateEGOne(.meetingSummary, dictationProvider: .egOne))
    #expect(!ProviderSetupSurface.mayActivateEGOne(.meetingSummary, dictationProvider: .s1Mini))
    #expect(!ProviderSetupSurface.mayActivateEGOne(.meetingSummary, dictationProvider: .openAI))
    #expect(!ProviderSetupSurface.mayActivateEGOne(.fileImport, dictationProvider: .egOne))
  }

  @Test("removing a bundled engine moves dictation, import and summaries off it, and nothing else")
  func removalMovesEverySurface() {
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    settings.llmProvider = .egOne
    settings.fileImportLLMProvider = .openAI
    settings.meetingSummaryLLMProvider = .egOne
    BundledEngineRemoval.moveSurfaces(off: .egOne, in: settings)
    #expect(settings.llmProvider == .appleIntelligence)
    #expect(settings.fileImportLLMProvider == .openAI, "a surface on another engine stays")
    #expect(
      settings.meetingSummaryLLMProvider == .appleIntelligence,
      "summaries no longer point at a removed EG-1")

    settings.meetingSummaryLLMProvider = .s1Mini
    BundledEngineRemoval.moveSurfaces(off: .s1Mini, in: settings)
    #expect(settings.meetingSummaryLLMProvider == .appleIntelligence, "a stored S1-mini moves too")
  }

  @Test("every engine choice has its own Summaries map identity")
  func choiceIdentities() {
    let ids = MeetingSummaryEngineChoices.providers.map(\.meetingSummaryMapID)
    #expect(Set(ids).count == 6)
    #expect(!ids.contains(.meetingSummaryEngine))
  }

  @Test("the automatic-summary switch now lives on the Summaries tab")
  func toggleMoved() throws {
    let node = try #require(SettingsMap.nodes.first { $0.id == .meetingWriteSummary })
    #expect(node.parent == .meetingsTabSummaries)
    #expect(node.destination == .meetings(.summaries))
  }
}

/// Item 10: the closed card's button and state, and the guarantee that choosing a model never
/// turns automatic summaries on or off.
@MainActor
@Suite("EnviousMeet Summaries card presentation (controls item 10)", .tags(.productOutcome))
struct MeetingSummaryCardPresentationTests {
  @Test("no model chosen: state none and the button says Choose model")
  func noModel() {
    let state = MeetingSummaryCardState.resolve(provider: .none, status: nil)
    #expect(state == .none)
    #expect(String(localized: state.changeButtonTitle) == "Choose model")
  }

  @Test("a chosen model that needs setup says Change and is not ready")
  func selectedNeedsSetup() {
    let needs = ProviderStatus(label: "Needs key", tone: .needsSetup)
    for status in [needs, ProviderStatus(label: "Broken", tone: .error), nil] {
      let state = MeetingSummaryCardState.resolve(provider: .openAI, status: status)
      #expect(state == .selectedNeedsSetup)
      #expect(String(localized: state.changeButtonTitle) == "Change")
    }
  }

  @Test("a chosen model that can run is ready and says Change")
  func ready() {
    let state = MeetingSummaryCardState.resolve(
      provider: .appleIntelligence, status: ProviderStatus(label: "Ready", tone: .ready))
    #expect(state == .ready)
    #expect(String(localized: state.changeButtonTitle) == "Change")
  }

  @Test("choosing a model leaves the automatic-summaries setting as it was")
  func choosingDoesNotTouchAutomaticSummaries() {
    for before in [false, true] {
      let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
      settings.meetingWriteSummary = before
      PolishSettings.setProvider(.openAI, on: .meetingSummary, in: settings)
      #expect(settings.meetingSummaryLLMProvider == .openAI)
      #expect(settings.meetingWriteSummary == before, "switch was \(before)")
    }
  }

  @Test("local and cloud engines keep their own group line on the card")
  func localAndCloudStayDistinct() throws {
    let local = try #require(PolishRailCatalog.entry(for: .appleIntelligence))
    let cloud = try #require(PolishRailCatalog.entry(for: .openAI))
    #expect(local.group.heading != cloud.group.heading)
  }
}

/// #4287: the summary engine card's status reuses AI Polish's readiness mapping.
@MainActor
@Suite("EnviousMeet Summaries card status (#4287)", .tags(.productOutcome))
struct MeetingSummariesCardStatusTests {
  private func facts(
    provider: LLMProvider, keySaved: Bool?,
    validation: LLMModelDiscoveryCoordinator.KeyValidationState
  ) -> PolishSetupFacts {
    PolishSetupFacts(
      egOneInstall: .installed(version: "1"), egOneHealth: .green,
      s1MiniInstall: .installed(version: "1"), s1MiniHealth: .green,
      appleStatus: .available, appleFailureReasons: [], appleIsChecking: false,
      validationProvider: provider, cloudValidation: validation, credentialRevisions: [:],
      cloudVerdicts: [:], openAIKeySaved: keySaved, geminiKeySaved: keySaved,
      claudeKeySaved: keySaved, ollamaSetup: .ready, ollamaModel: .installed)
  }

  @Test("no engine says nothing")
  func noEngine() {
    #expect(
      MeetingSummariesTab.cardStatus(
        provider: .none, model: "", facts: facts(provider: .none, keySaved: nil, validation: .idle),
        healthApplies: false)
        == nil)
  }

  @Test("an engine or model that cannot summarize says so")
  func cannotSummarize() {
    let label = String(localized: MeetingsCopy.summaryEngineCantSummarize)
    // #4443: EG-M summarizes when admitted; EG-1 (native or Ollama) is retired from summaries.
    let f = PolishSetupFacts(
      egOneInstall: .installed(version: "1"), egOneHealth: .green,
      s1MiniInstall: .installed(version: "1"), s1MiniHealth: .green,
      appleStatus: .available, appleFailureReasons: [], appleIsChecking: false,
      validationProvider: .egM, cloudValidation: .idle, credentialRevisions: [:],
      cloudVerdicts: [:], openAIKeySaved: nil, geminiKeySaved: nil,
      claudeKeySaved: nil, ollamaSetup: .ready, ollamaModel: .installed,
      egMInstall: .installed(version: "1.0"))
    #expect(
      MeetingSummariesTab.cardStatus(
        provider: .egM, model: "eg-m", facts: f, healthApplies: false,
        physicalMemoryBytes: 16 * (1 << 30))?
        .label != label)
    #expect(
      MeetingSummariesTab.cardStatus(
        provider: .egM, model: "eg-m", facts: f, healthApplies: false,
        physicalMemoryBytes: 8 * (1 << 30))?
        .label == label)
    #expect(
      MeetingSummariesTab.cardStatus(
        provider: .egOne, model: "eg-1", facts: f, healthApplies: false)?.label == label)
    #expect(
      MeetingSummariesTab.cardStatus(
        provider: .ollama, model: "eg-1:latest", facts: f, healthApplies: false)?.label
        == label)
  }

  @Test(
    "a supported engine shows the same readiness as AI Polish, for ready and missing-key states")
  func readinessMatchesAIPolish() {
    for (keySaved, validation) in [
      (Optional(true), LLMModelDiscoveryCoordinator.KeyValidationState.valid),
      (Optional(false), .idle),
    ] {
      let f = facts(provider: .openAI, keySaved: keySaved, validation: validation)
      let expected = ProviderStatusMapping.status(
        for: .openAI, context: ProviderStatusContext(selected: true, healthApplies: false), facts: f
      )
      let shown = MeetingSummariesTab.cardStatus(
        provider: .openAI, model: "gpt-4o-mini", facts: f, healthApplies: false)
      #expect(shown != nil, "a chosen cloud engine shows a status")
      #expect(shown == expected)
    }
  }
}

/// #4287 UAT finding: the setup card on the Summaries tab said what AI POLISH sends and does.
/// When these fail, the Summaries tab tells the user a summary sends their dictated text, app
/// name and custom words (it sends the meeting transcript and notes), or talks about dictation.
@MainActor
@Suite("EnviousMeet Summaries setup copy (#4287)", .tags(.productOutcome))
struct MeetingSummariesSetupCopyTests {
  @Test(
    "every cloud engine's summary lines name the transcript and notes, never dictation or polish")
  func cloudLines() throws {
    for provider in [LLMProvider.openAI, .gemini, .claude] {
      let key = try #require(ProviderSetupSummaryCopy.keyShort(provider))
      let privacy = try #require(ProviderSetupSummaryCopy.privacy(provider))
      for line in [key, privacy, ProviderSetupSummaryCopy.modelLine(provider)] {
        #expect(!line.localizedCaseInsensitiveContains("dictation"), "\(provider): \(line)")
        #expect(!line.localizedCaseInsensitiveContains("polish"), "\(provider): \(line)")
      }
      #expect(key.contains("transcript") && key.contains("notes"))
      #expect(privacy.contains("transcript") && privacy.contains("never audio"))
    }
    #expect(ProviderSetupSummaryCopy.privacy(.openAI)?.contains("store: false") == true)
    #expect(ProviderSetupSummaryCopy.privacy(.gemini)?.contains("store: false") == true)
    #expect(ProviderSetupSummaryCopy.privacy(.claude)?.contains("store: false") == false)
  }

  @Test("the missing-key notice and the Ollama model line describe summaries")
  func otherLines() {
    let missingKey = String(localized: ProviderSetupSummaryCopy.missingKey)
    #expect(missingKey.contains("summary"))
    #expect(!missingKey.localizedCaseInsensitiveContains("polish"))
    let ollama = ProviderSetupSummaryCopy.modelLine(.ollama)
    #expect(ollama.contains("transcript"))
    #expect(!ollama.contains("Prepare"))
  }
}
