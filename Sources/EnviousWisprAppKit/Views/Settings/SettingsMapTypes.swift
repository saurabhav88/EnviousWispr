import Foundation

/// What a Settings Map node is in the window's structure (#3482 plan §3.6).
enum SettingsMapStructure: Sendable {
  case window
  case page
  case tab
  case section
  case item
}

/// What a searchable item is, when the node is one. Structural nodes such as a tab can also be
/// searchable features.
enum SettingsMapItemKind: String, Sendable {
  case setting
  case choice
  case feature
  case action
}

/// Where a node's visible name comes from. Never an independently authored copy of a title the
/// interface already shows: a resource is the interface's own resource (same key, default value
/// and comment), a verbatim name is a shared product-name constant, and a dynamic name is
/// resolved by the interface's own resolver from typed runtime context.
enum SettingsMapTitle: Sendable {
  case resource(LocalizedStringResource)
  case verbatim(String)
  case dynamic(SettingsMapDynamicTitle)
}

/// What a searchable item says about itself: the line the interface shows under or beside its
/// name (#3482 plan §3.1). A resource is that line's own owner; `.runtime` marks a line the
/// control composes from state (a count, a device, a download state), which the map never samples.
enum SettingsMapDescription: Sendable {
  case resource(LocalizedStringResource)
  case runtime
}

/// The runtime-named nodes. Each case names one resolver; `SettingsMapTitleContext` carries its
/// inputs. The static map never stores a sampled runtime value.
enum SettingsMapDynamicTitle: Sendable, CaseIterable {
  case currentEngineHeading
  case lockedLanguage
  case startWordLanguage
  case inputDeviceName
  case inputSocketOption
  case appLanguageName
  case previewLanguage
  case providerName
  case providerSection
  case localModelTest
  case ollamaModelDownload
  case chimePreview
  case appleIntelligenceStatus
  case apiKeyReveal
  case apiKeyLink
  case transcribeFileStep
  case previewLanguagesInstall
}

/// When a node's control is on screen. Named conditions only, so the render tests can put the
/// window in each state; `.always` controls are present whenever their destination is shown.
enum SettingsMapVisibility: Sendable {
  case always
  case engineChoicesExpanded
  case fastSelected
  case fastDeliveryAction
  case whisperSetupState
  case languageSectionAvailable
  case languageLocked
  case stopOnSilenceOn
  case spokenPunctuationOn
  case multiInputDevice
  case previewChoicesExpanded
  case pillShowsWords
  /// The learning memory holds something Forget would delete (#3975).
  case learnMemoryStored
  case universalSetupState
  case appleLanguagePacks
  case previewLanguageKnown
  case previewLanguageMissing
  case aiPolishEnabled
  case providerSelected
  case providerSetupState
  case apiKeyProvider
  case apiKeySaved
  case apiKeyDraftNonempty
  case relaunchNeeded
  case permissionState
  case crashReportsChanged
  case snippetsEmpty
  case snippetsListed
  case wordsListed
  case searchHasQuery
  case stickyKeysTapAvailable
}

/// One node of the Settings Map.
struct SettingsMapNode: Sendable {
  let id: SettingsMapID
  // periphery:ignore - Settings Map metadata read by tests, the export and PR B search (#3482); no production reader until PR B
  let structure: SettingsMapStructure
  /// Set when the node is a searchable entry.
  let item: SettingsMapItemKind?
  let title: SettingsMapTitle
  /// The item's short line, when it has one; nil for structure and for items without a line.
  let description: SettingsMapDescription?
  // periphery:ignore - Settings Map metadata read by tests, the export and PR B search (#3482); no production reader until PR B
  let parent: SettingsMapID?
  // periphery:ignore - Settings Map metadata read by tests, the export and PR B search (#3482); no production reader until PR B
  /// The page (and Dictation or App tab) the node lives on.
  let destination: SettingsDestination?
  // periphery:ignore - Settings Map metadata read by tests, the export and PR B search (#3482); no production reader until PR B
  /// The Dictionary tab, for Dictionary nodes. PR A records it; selection stays where it is.
  let dictionaryTab: DictionaryTab?
  // periphery:ignore - Settings Map metadata read by tests, the export and PR B search (#3482); no production reader until PR B
  let visibility: SettingsMapVisibility
  // periphery:ignore - Settings Map metadata read by tests, the export and PR B search (#3482); no production reader until PR B
  /// The registered control an arrival points at: the node itself or its row or card. Every
  /// searchable entry has one; structural nodes need none.
  let target: SettingsMapID?
  // periphery:ignore - Settings Map metadata read by tests, the export and PR B search (#3482); no production reader until PR B
  /// Where an arrival goes, in order, when the target is not on screen.
  let fallbacks: [SettingsMapID]
}

/// Why a shared settings control deliberately has no Settings Map identity. Only reasons the
/// approved plan names (§3.4, §5); never "test", "legacy" or "not migrated yet".
enum SettingsMapExemption: String, Sendable, CaseIterable {
  /// Transcribe a File: only the page and its fixed step bar are indexed; wizard controls are not.
  case transcribeFileWizard
  /// #4287 (founder 2026-10-31, decision A): the AI Polish setup card shown on the EnviousMeet
  /// Summaries tab. Its controls are AI Polish's own, searched there; on the Summaries tab only
  /// the tab, the summary engine card and its choices are indexed.
  case meetingSummarySetup
  /// Vocabulary pack list and detail (plan §5).
  case vocabularyPackContent
  /// Learning setup actions such as model download and contacts import (plan §5).
  case learningSetupAction
  /// An individual snippet or other user record; its content is never indexed.
  case userContent
  /// A control inside a sheet or popover, which is not an arrival target (§3.4).
  case sheetOrPopoverContent
  /// A row that only reports state and offers no setting or action.
  case statusLine
  /// The bundled model's Remove action (plan §5).
  case bundledModelRemove
  /// #4473: a control on an EG-1 size card that is not the size in use. It repeats the selected
  /// card's action, whose own map identity is the search target; an identity is on screen once.
  case egOneOtherSizeCard
  /// The saved-key retry action (plan §5).
  case savedKeyRetry
  /// The "Switching from another dictation app?" card (#3034): a discovery link with no
  /// setting. The import it opens keeps its own map id, which is the search target.
  case switchingHandoffCard
  /// Test-host render fixtures only (catalog German in the English test host, layout stress
  /// strings). No shipped page may report it; SettingsMapRenderingTests fails if one does, and
  /// SettingsMapRegistrationTests forbids the fixture forms in shipped code.
  case renderFixture
}
