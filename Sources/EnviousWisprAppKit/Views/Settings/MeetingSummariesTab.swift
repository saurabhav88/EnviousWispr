import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprServices
import SwiftUI

/// #4287: the engines the Summaries tab offers, in the AI Polish list's order. S1-mini is left
/// out (founder 2026-10-31: tested, not good enough to summarize).
enum MeetingSummaryEngineChoices {
  static let providers: [PolishRailProvider] =
    [PolishRailCatalog.egM]
    + PolishRailCatalog.all.filter {
      $0.provider != .egOne && $0.provider != .s1Mini
    }

  /// Whether a provider card can be picked now. The single gate is `MeetingSummary.capability`.
  static func isSelectable(
    _ provider: LLMProvider,
    physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  ) -> Bool {
    switch provider {
    case .egM: return LLMProvider.isEGMSupported(physicalMemoryBytes: physicalMemoryBytes)
    case .appleIntelligence, .ollama, .openAI, .gemini, .claude: return true
    case .egOne, .s1Mini, .none: return false
    }
  }

  /// The line under a card's name: where it runs, or why it cannot be picked yet.
  static func subtitle(
    for entry: PolishRailProvider,
    physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  ) -> String {
    if isSelectable(entry.provider, physicalMemoryBytes: physicalMemoryBytes) {
      return entry.group.heading
    }
    if entry.provider == .egM {
      return String(localized: MeetingsCopy.engineRequires16GBMemory)
    }
    return String(localized: MeetingsCopy.engineComingSoon)
  }
}

/// Item 10: what the Summaries engine card's closed state says, decided in one pure place.
/// `none` (nothing chosen: the button says "Choose model"), `selectedNeedsSetup` (chosen but not
/// yet able to run: the status chip names the setup need) and `ready` (chosen and able to run).
/// Choosing a model never turns on automatic summaries; that switch is its own setting.
enum MeetingSummaryCardState: Equatable {
  case none
  case selectedNeedsSetup
  case ready

  /// `status` is the card's live status (`MeetingSummariesTab.cardStatus`); nil with a chosen
  /// engine means readiness was never observed, which is not "ready".
  static func resolve(provider: LLMProvider, status: ProviderStatus?) -> MeetingSummaryCardState {
    guard provider != .none else { return .none }
    return status?.tone == .ready ? .ready : .selectedNeedsSetup
  }

  /// The closed card's button: "Choose model" until a model is chosen, then "Change".
  var changeButtonTitle: LocalizedStringResource {
    switch self {
    case .none:
      return LocalizedStringResource(
        "Choose model",
        comment:
          "EnviousMeet Summaries tab: button on the summary engine card while no model is chosen.")
    case .selectedNeedsSetup, .ready:
      return SettingsItemCopy.Shared.change
    }
  }
}

/// #4287: EnviousMeet's Summaries tab (founder decisions 7-12, plan I4): the automatic-summary
/// switch, the summary engine card with its engine choices, and the chosen engine's AI Polish
/// setup controls on the `.meetingSummary` surface, all independent of dictation's AI Polish.
struct MeetingSummariesTab: View {
  var physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  @Environment(SettingsManager.self) private var settings
  @Environment(SetupCoordinator.self) private var setup
  @Environment(AIAvailabilityCoordinator.self) private var aiAvailability
  @Environment(LLMModelDiscoveryCoordinator.self) private var llmDiscovery
  @Environment(SavedKeyPresence.self) private var savedKeyPresence
  @Environment(ChatGPTAccountStatus.self) private var chatGPTAccount
  @Environment(ChatGPTSignInCoordinator.self) private var chatGPTSignIn
  @Environment(LocalPolishRuntimeSet.self) private var localPolishRuntimes
  @Environment(ModelDeliveryHome.self) private var modelDelivery: ModelDeliveryHome?
  @State private var setupModel = ProviderSetupModel()
  @State private var choicesOpen: Bool?
  @FocusState private var nameFieldFocused: Bool
  @FocusState private var contextFieldFocused: Bool

  private var provider: LLMProvider { settings.effectiveMeetingSummaryLLMProvider }

  /// The choices stay closed until the user asks (Change): with no engine the card says what
  /// is needed and lets them choose later, rather than offering to "keep" an engine they never had.
  private var isExpanded: Binding<Bool> {
    Binding(
      get: { choicesOpen ?? false },
      set: { choicesOpen = $0 })
  }

  var body: some View {
    SettingsContentView {
      VStack(alignment: .leading, spacing: 16) {
        BrandedSection {
          BrandedRow(showDivider: false) { MeetingWriteSummaryRow() }
        }
        SettingsSummaryCard(
          map: .id(.meetingSummaryEngine),
          isExpanded: isExpanded,
          changeAccessibilityLabel: MeetingsCopy.changeSummaryEngine,
          change: .meetingSummaryEngineChange,
          keepCurrent: .meetingSummaryEngineKeepCurrent
        ) {
          summary
        } status: {
          status
        } choices: {
          choiceGrid
        }
        .changeButton(
          title: MeetingSummaryCardState.resolve(provider: provider, status: nil).changeButtonTitle,
          spoken: provider == .none
            ? MeetingsCopy.chooseSummaryEngine : MeetingsCopy.changeSummaryEngine)
        MeetingEGMUpgradeCard(physicalMemoryBytes: physicalMemoryBytes)
          .settingsMapExemptScope(.meetingSummarySetup, when: true)
        // An engine that cannot be picked shows no setup.
        if provider != .none,
          MeetingSummaryEngineChoices.isSelectable(
            provider, physicalMemoryBytes: physicalMemoryBytes)
        {
          ProviderSetupSection(model: setupModel, surface: .meetingSummary)
        }
        aboutYouSection
      }
    }
    .modifier(ProviderSetupLifecycle(model: setupModel, surface: .meetingSummary))
    // #4321: the Summaries leave dialog says "key not saved yet" when a typed key for the
    // summary engine was not saved. Only this yes/no leaves the tab; the draft stays here.
    .preference(
      key: PolishSetupUnsavedKeyDraftKey.self, value: setupModel.hasUnsavedKeyDraft(for: provider))
  }

  @ViewBuilder
  private var summary: some View {
    if let entry = PolishRailCatalog.entry(for: provider) {
      HStack(alignment: .center, spacing: 12) {
        ProviderLogoTile(provider: provider, size: 36, isSelected: true)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(entry.name).settingsRowLabel()
          Text(entry.group.heading).font(.stRowHelper).foregroundStyle(.stTextSecondary)
        }
        Spacer(minLength: 8)
      }
      .accessibilityElement(children: .combine)
    } else {
      noEngineSummary
    }
  }

  /// The chosen engine's status on the card: "Can't write summaries" when summary capability
  /// refuses it, otherwise the same readiness the AI Polish card shows (`ProviderStatusMapping`
  /// over the live setup facts, read for the summary surface's own provider and model).
  @ViewBuilder
  private var status: some View {
    if let status = Self.cardStatus(
      provider: provider, model: settings.effectiveMeetingSummaryLLMModel, facts: statusFacts,
      healthApplies: false, chatGPT: chatGPTSignIn.setupState(on: .meetingSummary),
      physicalMemoryBytes: physicalMemoryBytes)
    {
      ProviderStatusChip(status: status, isHeadline: true)
    }
  }

  /// The setup facts, as `ProviderSetupSection` builds them, for this surface's provider. A key
  /// verdict counts only when the shared discovery state is about this provider.
  private var statusFacts: PolishSetupFacts {
    let aboutThisSurface = llmDiscovery.stateProvider == provider
    return .live(
      localPolishRuntimes: localPolishRuntimes,
      egOneSize: settings.preferredEGOneSize,
      aiAvailability: aiAvailability, setup: setup,
      validationProvider: aboutThisSurface ? llmDiscovery.stateProvider : nil,
      cloudValidation: aboutThisSurface ? llmDiscovery.keyValidationState : .idle,
      openAIKeySaved: setupModel.openAIKeySaved, geminiKeySaved: setupModel.geminiKeySaved,
      claudeKeySaved: setupModel.claudeKeySaved,
      savedKeyPresence: savedKeyPresence,
      cloudVerdicts: llmDiscovery.cloudVerdicts,
      ollamaModel: settings.meetingSummaryOllamaModel,
      // #4353: the status chip reads the key; the model warning is the monitor's.
      selectedCloudModel: nil, cloudModelEvidence: [:],
      chatGPTPlan: chatGPTAccount.planFact,
      egmState: modelDelivery.flatMap { $0.egmHandle == nil ? nil : $0.egmState })
  }

  /// Pure, for tests: nil says nothing (no engine, or a state never observed).
  static func cardStatus(
    provider: LLMProvider, model: String, facts: PolishSetupFacts, healthApplies: Bool,
    chatGPT: ChatGPTSetupState? = nil,
    physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  ) -> ProviderStatus? {
    guard provider != .none else { return nil }
    if MeetingSummary.capability(
      provider, model: model, ollamaModelIsRemote: nil, physicalMemoryBytes: physicalMemoryBytes)
      == .notForSummaries
    {
      return ProviderStatus(
        label: String(localized: MeetingsCopy.summaryEngineCantSummarize), tone: .unavailable)
    }
    // Health is read only where the engine may be started: dictation's AI Polish page, and
    // (#4328) this tab when dictation's own engine is EG-1 too.
    return ProviderStatusMapping.status(
      for: provider,
      context: ProviderStatusContext(
        selected: true, healthApplies: healthApplies, chatGPT: chatGPT),
      facts: facts)
  }

  /// With no engine chosen the card opens on its choices, which replace the summary slot, so
  /// the no-engine line leads the choices.
  private var choiceGrid: some View {
    VStack(alignment: .leading, spacing: 12) {
      if provider == .none { noEngineSummary }
      engineCards
    }
  }

  private var noEngineSummary: some View {
    EngineSummaryContent(
      icon: "sparkles", name: String(localized: MeetingsCopy.summaryEngineNone),
      short: String(localized: MeetingsCopy.summaryEngineNoneShort))
  }

  private var aboutYouSection: some View {
    @Bindable var bindableSettings = settings
    return VStack(alignment: .leading, spacing: DesignSpacing.md) {
      Text(
        String(
          localized: "About you",
          comment: "EnviousMeet Summaries: optional user identity section heading."
        ).uppercased()
      )
      .font(.stSectionHeader)
      .tracking(0.6)
      .foregroundStyle(.stAccent)
      .accessibilityAddTraits(.isHeader)
      .padding(.leading, 4)

      BrandedSection {
        BrandedRow {
          let nameTitle = LocalizedStringResource(
            "Your name",
            comment: "EnviousMeet Summaries: optional user name row title.")
          SettingsRow(
            notInSettingsMap: .statusLine,
            icon: "person",
            title: nameTitle,
            short: LocalizedStringResource(
              "Optional. Learned automatically from your calendar invite when available.",
              comment: "EnviousMeet Summaries: optional user name row subtitle."),
            help: LocalizedStringResource(
              "Helps meeting summaries recognize who you are on the call and when reading your own notes.",
              comment: "EnviousMeet Summaries: help for optional user name field.")
          ) {
            TextField(
              SettingsManager.autoDetectedUserFullName()
                ?? String(
                  localized: "Optional",
                  comment: "EnviousMeet Summaries: placeholder when no name is set."),
              text: $bindableSettings.meetingSummaryUserName
            )
            .textFieldStyle(.plain)
            .font(.stBody)
            .settingsFieldChrome(focused: $nameFieldFocused)
            .frame(minWidth: 180, maxWidth: 260)
            .accessibilityIdentifier("meetings.summaries.userName")
            .accessibilityLabel(Text(nameTitle))
          }
        }
        BrandedRow(showDivider: false) {
          let roleTitle = LocalizedStringResource(
            "Role or company",
            comment: "EnviousMeet Summaries: optional user role or company row title.")
          SettingsRow(
            notInSettingsMap: .statusLine,
            icon: "briefcase",
            title: roleTitle,
            short: LocalizedStringResource(
              "Optional background for summaries. A meeting's calendar invite takes priority.",
              comment: "EnviousMeet Summaries: optional user role or company row subtitle."),
            help: LocalizedStringResource(
              "Gives local and cloud summary models helpful context for impromptu calls without a calendar invite.",
              comment: "EnviousMeet Summaries: help for optional user role or company field.")
          ) {
            TextField(
              String(
                localized: "Optional, e.g. Product Lead at Acme",
                comment: "EnviousMeet Summaries: placeholder for role or company field."),
              text: $bindableSettings.meetingSummaryUserContext
            )
            .textFieldStyle(.plain)
            .font(.stBody)
            .settingsFieldChrome(focused: $contextFieldFocused)
            .frame(minWidth: 180, maxWidth: 260)
            .accessibilityIdentifier("meetings.summaries.userContext")
            .accessibilityLabel(Text(roleTitle))
          }
        }
      }
    }
    .settingsMapExemptScope(.meetingSummarySetup, when: true)
  }

  private var engineCards: some View {
    LazyVGrid(
      columns: [GridItem(.adaptive(minimum: 150), spacing: 10, alignment: .top)],
      alignment: .leading, spacing: 10
    ) {
      ForEach(MeetingSummaryEngineChoices.providers) { entry in
        let selectable = MeetingSummaryEngineChoices.isSelectable(
          entry.provider, physicalMemoryBytes: physicalMemoryBytes)
        MeetingSummaryEngineCard(
          entry: entry,
          subtitle: MeetingSummaryEngineChoices.subtitle(
            for: entry, physicalMemoryBytes: physicalMemoryBytes),
          isSelected: provider == entry.provider,
          isSelectable: selectable
        ) {
          PolishSettings.setProvider(entry.provider, on: .meetingSummary, in: settings)
          choicesOpen = false
        }
      }
    }
  }
}

/// One engine choice: the provider's real logo, name and where it runs, like the Transcribe a
/// File polish cards. A card that cannot be picked is disabled for the pointer, the keyboard and
/// VoiceOver, and says why.
struct MeetingSummaryEngineCard: View {
  let entry: PolishRailProvider
  let subtitle: String
  let isSelected: Bool
  let isSelectable: Bool
  let onSelect: () -> Void

  var body: some View {
    Button(action: onSelect) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          ProviderLogoTile(provider: entry.provider, size: 26, isSelected: isSelected)
          Spacer(minLength: 4)
          Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isSelected ? Color.stAccent : Color.stTextSecondary)
            .accessibilityHidden(true)
        }
        Text(entry.name).font(.stRowLabel).fixedSize(horizontal: false, vertical: true)
        Text(subtitle)
          .font(.stRowHelper)
          .foregroundStyle(Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(12)
      .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
      .background {
        let shape = RoundedRectangle(cornerRadius: 10)
        if isSelected {
          SunlitSelectedFill(shape: shape, tint: .stAccentLight)
        } else {
          shape.fill(.sunlitCard(.stSectionBg))
        }
      }
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .strokeBorder(
            isSelected ? Color.stAccent : Color.stDivider, lineWidth: isSelected ? 1.5 : 1
          )
          .allowsHitTesting(false)
      )
      .contentShape(Rectangle())
      .opacity(isSelectable ? 1 : 0.55)
    }
    .buttonStyle(.plain)
    .disabled(!isSelectable)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .settingsMapRegistration(entry.meetingSummaryMapID)
  }
}
