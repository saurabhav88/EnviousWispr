import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprLLM
@testable import EnviousWisprServices

/// #1914: eviction is suppressed for models the Ollama daemon proxies to its
/// own servers, and for nothing else.
///
/// Why the observation point is a scheduling seam rather than the connector's
/// network seam: suppression happens BEFORE any connector exists, so
/// `OllamaConnector.networkExecutor` sits downstream of the gate and can never
/// see a request that was never scheduled. `evictionScheduler` observes the one
/// call site that produces the network path at all.
///
/// The positive controls matter as much as the suppression tests. An
/// implementation that skipped EVERYTHING would satisfy every zero-eviction
/// assertion here while silently disabling the #286 VRAM unload, so local and
/// unknown models each have their own must-evict test.
@MainActor
@Suite("PipelineSettingsSync Ollama eviction suppression (#1914)", .tags(.localParallel))
struct PipelineSettingsSyncOllamaEvictionTests {

  // MARK: - Fixture

  /// Records every model the sync home actually scheduled for eviction.
  private final class EvictionRecorder {
    private(set) var scheduled: [String] = []
    func record(_ model: String) { scheduled.append(model) }
  }

  private func catalogRow(_ name: String, isRemote: Bool) -> OllamaDownloadedModel {
    OllamaDownloadedModel(
      exactName: name,
      canonicalName: OllamaSetupService.canonicalModelName(name),
      parameterSize: "4B",
      parameterBillions: 4,
      fileSizeBytes: 2_900_000_000,
      displayName: name,
      facts: OllamaModelFacts(isRemote: isRemote, thinks: false)
    )
  }

  /// Builds a real `PipelineSettingsSync`, wired to the PRODUCTION lookup
  /// helper over a fixture catalog. The lookup is deliberately not a
  /// test-written predicate: a hand-rolled matcher would prove only that the
  /// copy works, and canonical matching is exactly where a copy would drift.
  private func makeSync(
    catalog: [OllamaDownloadedModel],
    lookupCounter: (() -> Void)? = nil,
    summaryPin: @escaping @MainActor () -> String? = { nil },
    importPin: @escaping @MainActor () -> String? = { nil },
    summaryDemand: @escaping @MainActor () -> Set<String> = { [] }
  ) -> (PipelineSettingsSync, SettingsManager, EvictionRecorder) {
    let audio = RouterTestAudioCapture()
    let asr = RouterTestASRManager()
    let store = DictationRuntimeFixtures.tempStore()
    let pipeline = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisperDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: store)
    let settings = SettingsManager(
      defaults: TestDefaults.suite("SM-1914-evict-\(UUID().uuidString)")!)
    let recorder = EvictionRecorder()

    let sync = PipelineSettingsSync(
      drivers: DictationDriverRoster(parakeet: pipeline, whisper: whisperDriver),
      audioCapture: audio,
      asrManager: asr,
      hotkeyService: HotkeyService(effects: RecordingDesktopHotkeyEffects()), cloudModelList: { nil },
      ollamaRemotenessLookup: { model in
        lookupCounter?()
        return PipelineSettingsSync.ollamaRemoteness(of: model, in: catalog)
      },
      importPinnedOllamaModel: importPin,
      summaryPinnedOllamaModel: summaryPin,
      summaryOllamaDemand: summaryDemand
    )
    sync.evictionScheduler = { recorder.record($0) }
    return (sync, settings, recorder)
  }

  /// Arms `first`, seeds the tracker, then switches to `second`.
  private func swap(
    from first: String, to second: String,
    catalog: [OllamaDownloadedModel],
    lookupCounter: (() -> Void)? = nil
  ) -> EvictionRecorder {
    let (sync, settings, recorder) = makeSync(catalog: catalog, lookupCounter: lookupCounter)
    settings.llmProvider = .ollama
    settings.ollamaModel = first
    sync.applyInitialSettings(settings)
    #expect(recorder.scheduled.isEmpty, "seeding must never evict")

    settings.ollamaModel = second
    sync.handleSettingChanged(.ollamaModel, settings: settings)
    return recorder
  }

  // MARK: - The import's own model (#2772)

  /// With dictation elsewhere, the import's Ollama model was never tracked, so walking
  /// away from it left it resident for the whole keep-alive window. Found by the cloud
  /// review of PR #2786.
  @Test("an import-only Ollama model is evicted when the import switches away from it")
  func importOnlyModelIsEvicted() {
    let (sync, settings, recorder) = makeSync(
      catalog: [catalogRow("mistral", isRemote: false), catalogRow("llama3", isRemote: false)])
    settings.llmProvider = .appleIntelligence
    settings.fileImportLLMProvider = .ollama
    settings.fileImportOllamaModel = "mistral"
    sync.applyInitialSettings(settings)
    #expect(recorder.scheduled.isEmpty, "seeding must never evict")

    settings.fileImportOllamaModel = "llama3"
    sync.handleSettingChanged(.fileImportOllamaModel, settings: settings)
    #expect(recorder.scheduled == ["mistral"])
  }

  // MARK: - Meeting summary work (#4287, #3853)

  private var localModels: [OllamaDownloadedModel] {
    ["mistral", "llama3", "qwen3"].map { catalogRow($0, isRemote: false) }
  }

  /// Mutable fixture state read by the sync's closures (a captured `var` would be a data race).
  @MainActor
  private final class OllamaWork {
    var demand: Set<String> = []
    var summaryPin: String?
    var importPin: String?
  }

  /// What the summary hook does for a model a local summary used: record it, then retry once.
  private func summaryUsed(_ sync: PipelineSettingsSync, _ model: String, settings: SettingsManager) {
    sync.recordOllamaModelUsedByOneOffWork(model)
    sync.retryDeferredOllamaEviction(settings: settings)
  }

  private func makeWorkSync(_ work: OllamaWork, catalog: [OllamaDownloadedModel]? = nil)
    -> (PipelineSettingsSync, SettingsManager, EvictionRecorder)
  {
    makeSync(
      catalog: catalog ?? localModels,
      summaryPin: { work.summaryPin }, importPin: { work.importPin },
      summaryDemand: { work.demand })
  }

  /// #3853 (#4360): the summary SETTING no longer keeps a model wanted. Only summary work does
  /// (`summaryOllamaDemand`), and a model a local summary used is owed an unload once nothing
  /// holds it.
  @Test("a model a summary used is evicted once, after the summary work ends")
  func usedSummaryModelIsEvictedWhenWorkEnds() {
    let work = OllamaWork()
    work.demand = ["mistral"]
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .appleIntelligence
    settings.meetingSummaryLLMProvider = .ollama
    settings.meetingSummaryOllamaModel = "mistral"
    sync.applyInitialSettings(settings)
    #expect(recorder.scheduled.isEmpty, "seeding must never evict")

    summaryUsed(sync, "mistral", settings: settings)
    #expect(recorder.scheduled.isEmpty, "held while the summary work needs it")

    work.demand = []
    sync.retryDeferredOllamaEviction(settings: settings)
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled == ["mistral"], "the setting still names it, and it is evicted once")
  }

  /// #3853 (#4851): a Polish again with run reports its Ollama model at its end. Recording alone
  /// schedules nothing; the release retry pays it once, and only after the run's pin clears.
  @Test("a model a one-off run used is evicted once, only after its pin clears")
  func oneOffRunModelIsEvictedAfterItsPinClears() {
    let work = OllamaWork()
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .appleIntelligence
    sync.applyInitialSettings(settings)

    sync.recordOllamaModelUsedByOneOffWork("mistral")
    #expect(recorder.scheduled.isEmpty, "recording alone never evicts")
    work.importPin = "mistral"
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled.isEmpty, "the run still pins it")

    work.importPin = nil
    sync.retryDeferredOllamaEviction(settings: settings)
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled == ["mistral"])
  }

  @Test("a one-off run's model that dictation selects is kept")
  func oneOffRunModelSelectedByDictationIsKept() {
    let work = OllamaWork()
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .ollama
    settings.ollamaModel = "mistral"
    sync.applyInitialSettings(settings)

    sync.recordOllamaModelUsedByOneOffWork("mistral")
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled.isEmpty)
  }

  @Test("the summary setting alone keeps nothing: dictation leaving its model evicts it")
  func summarySettingAloneKeepsNothing() {
    let (sync, settings, recorder) = makeSync(catalog: localModels)
    settings.llmProvider = .ollama
    settings.ollamaModel = "mistral"
    settings.meetingSummaryLLMProvider = .ollama
    settings.meetingSummaryOllamaModel = "mistral:latest"
    sync.applyInitialSettings(settings)

    settings.ollamaModel = "llama3"
    sync.handleSettingChanged(.ollamaModel, settings: settings)
    #expect(recorder.scheduled == ["mistral"])
  }

  @Test("final-pass demand alone creates no unload candidate")
  func finalPassDemandAloneCreatesNoCandidate() {
    let work = OllamaWork()
    work.demand = ["mistral"]
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .appleIntelligence
    settings.meetingSummaryLLMProvider = .ollama
    settings.meetingSummaryOllamaModel = "mistral"
    sync.applyInitialSettings(settings)

    sync.retryDeferredOllamaEviction(settings: settings)
    work.demand = []
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled.isEmpty, "nothing of ours loaded it")
  }

  @Test("dictation leaving a model summary work holds keeps it pending, and it goes once")
  func summaryDemandHoldsDictationsPreviousModel() {
    let work = OllamaWork()
    work.demand = ["mistral:latest"]
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .ollama
    settings.ollamaModel = "mistral"
    sync.applyInitialSettings(settings)

    settings.ollamaModel = "llama3"
    sync.handleSettingChanged(.ollamaModel, settings: settings)
    #expect(recorder.scheduled.isEmpty, "held while summary work needs it")

    work.demand = []
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled == ["mistral"])
  }

  @Test("both trackers leaving a model summary work holds keep it pending, and it goes once")
  func summaryDemandHoldsBothTrackersPreviousModel() {
    let work = OllamaWork()
    work.demand = ["mistral"]
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .ollama
    settings.ollamaModel = "mistral"
    settings.fileImportLLMProvider = .ollama
    settings.fileImportOllamaModel = "mistral"
    sync.applyInitialSettings(settings)

    settings.ollamaModel = "llama3"
    settings.fileImportOllamaModel = "qwen3"
    sync.handleSettingChanged(.fileImportOllamaModel, settings: settings)
    #expect(recorder.scheduled.isEmpty, "held while summary work needs it")

    work.demand = []
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled == ["mistral"])
  }

  @Test("a running summary call's model is not evicted, and goes once the call is over")
  func runningSummaryCallPinsItsModel() {
    let work = OllamaWork()
    work.summaryPin = "mistral:latest"
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .appleIntelligence
    sync.applyInitialSettings(settings)

    summaryUsed(sync, "mistral", settings: settings)
    #expect(recorder.scheduled.isEmpty, "deferred while the call uses it")

    work.summaryPin = nil
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled == ["mistral"])
  }

  @Test("a running import call's model is not evicted for a summary, and goes once it is over")
  func runningImportCallPinsSummaryUsedModel() {
    let work = OllamaWork()
    work.importPin = "mistral"
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .appleIntelligence
    sync.applyInitialSettings(settings)

    summaryUsed(sync, "mistral", settings: settings)
    #expect(recorder.scheduled.isEmpty, "the import call still uses it")

    work.importPin = nil
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled == ["mistral"])
  }

  @Test("a model dictation selects is kept while a summary used it, and goes once dictation leaves")
  func dictationSelectionKeepsUsedSummaryModel() {
    let (sync, settings, recorder) = makeSync(catalog: localModels)
    settings.llmProvider = .ollama
    settings.ollamaModel = "mistral:latest"
    sync.applyInitialSettings(settings)

    summaryUsed(sync, "mistral", settings: settings)
    #expect(recorder.scheduled.isEmpty, "dictation still selects it")

    settings.ollamaModel = "llama3"
    sync.handleSettingChanged(.ollamaModel, settings: settings)
    #expect(recorder.scheduled == ["mistral:latest"], "one unload, from the tracker; the map adds none")
  }

  @Test("a model the import selects is kept while a summary used it")
  func importSelectionKeepsUsedSummaryModel() {
    let (sync, settings, recorder) = makeSync(catalog: localModels)
    settings.llmProvider = .appleIntelligence
    settings.fileImportLLMProvider = .ollama
    settings.fileImportOllamaModel = "mistral"
    sync.applyInitialSettings(settings)

    summaryUsed(sync, "mistral", settings: settings)
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled.isEmpty, "the import still selects it")
  }

  @Test("two models two summaries used are each evicted once")
  func twoUsedSummaryModelsAreEachEvictedOnce() {
    let work = OllamaWork()
    work.demand = ["mistral", "llama3"]
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .appleIntelligence
    sync.applyInitialSettings(settings)

    summaryUsed(sync, "mistral", settings: settings)
    summaryUsed(sync, "llama3", settings: settings)
    #expect(recorder.scheduled.isEmpty)

    work.demand = []
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(Set(recorder.scheduled) == ["mistral", "llama3"] && recorder.scheduled.count == 2)
  }

  @Test("a model proven remote is never scheduled for eviction by a summary")
  func usedRemoteSummaryModelIsNotEvicted() {
    let (sync, settings, recorder) = makeSync(
      catalog: [catalogRow("kimi", isRemote: true)])
    settings.llmProvider = .appleIntelligence
    sync.applyInitialSettings(settings)

    summaryUsed(sync, "kimi", settings: settings)
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled.isEmpty)
  }

  /// A tracker stuck behind a pin never sees a model the other surface holds. The model goes
  /// to the pending map instead, so it is still unloaded once nothing holds it.
  @Test("a model held by the other surface while its tracker is pinned is still evicted once")
  func heldModelOfAStuckTrackerIsEvicted() {
    let work = OllamaWork()
    work.importPin = "llama3"
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .ollama
    settings.ollamaModel = "mistral"
    settings.fileImportLLMProvider = .ollama
    settings.fileImportOllamaModel = "llama3"
    sync.applyInitialSettings(settings)

    settings.fileImportOllamaModel = "mistral"
    sync.handleSettingChanged(.fileImportOllamaModel, settings: settings)
    #expect(recorder.scheduled.isEmpty, "the import's tracker waits on its pinned run")

    settings.ollamaModel = "qwen3"
    sync.handleSettingChanged(.ollamaModel, settings: settings)
    #expect(recorder.scheduled.isEmpty, "the import still selects mistral")

    settings.fileImportOllamaModel = "qwen3"
    sync.handleSettingChanged(.fileImportOllamaModel, settings: settings)
    #expect(recorder.scheduled == ["mistral"], "nothing holds mistral now, though llama3 is pinned")

    work.importPin = nil
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect(recorder.scheduled.filter { $0 == "mistral" }.count == 1)
    #expect(recorder.scheduled.contains("llama3"))
  }

  /// Both trackers and the pending map all owe the same model in ONE reconcile: one unload.
  @Test("both trackers and a used summary model leaving in one pass schedule one unload")
  func bothTrackersAndUsedSummaryModelScheduleOnce() {
    let work = OllamaWork()
    work.demand = ["mistral"]
    let (sync, settings, recorder) = makeWorkSync(work)
    settings.llmProvider = .ollama
    settings.ollamaModel = "mistral"
    settings.fileImportLLMProvider = .ollama
    settings.fileImportOllamaModel = "mistral:latest"
    sync.applyInitialSettings(settings)
    summaryUsed(sync, "mistral", settings: settings)
    #expect(recorder.scheduled.isEmpty)

    settings.ollamaModel = "llama3"
    settings.fileImportOllamaModel = "qwen3"
    work.demand = []
    sync.handleSettingChanged(.fileImportOllamaModel, settings: settings)
    sync.retryDeferredOllamaEviction(settings: settings)
    #expect([["mistral"], ["mistral:latest"]].contains(recorder.scheduled))
  }

  /// The other way round is the reason this is two trackers and not one: a model the import
  /// leaves is not idle while dictation still selects it.
  @Test("the import's previous model is kept while dictation still selects it")
  func importPreviousModelStaysWhileDictationWantsIt() {
    let (sync, settings, recorder) = makeSync(
      catalog: [catalogRow("mistral", isRemote: false), catalogRow("llama3", isRemote: false)])
    settings.llmProvider = .ollama
    settings.ollamaModel = "mistral"
    settings.fileImportLLMProvider = .ollama
    settings.fileImportOllamaModel = "mistral"
    sync.applyInitialSettings(settings)

    settings.fileImportOllamaModel = "llama3"
    sync.handleSettingChanged(.fileImportOllamaModel, settings: settings)
    #expect(recorder.scheduled.isEmpty, "evicted the model dictation is about to use")
  }

  /// The two surfaces can hold the same model under different spellings, and the model is
  /// still wanted. Found by the cloud review of PR #2786.
  @Test("a model dictation selects under its bare name is kept when the import leaves its :latest twin")
  func spellingsAreOneModelForStillWanted() {
    let (sync, settings, recorder) = makeSync(
      catalog: [catalogRow("llama3.2:latest", isRemote: false), catalogRow("mistral", isRemote: false)])
    settings.llmProvider = .ollama
    settings.ollamaModel = "llama3.2"
    settings.fileImportLLMProvider = .ollama
    settings.fileImportOllamaModel = "llama3.2:latest"
    sync.applyInitialSettings(settings)

    settings.fileImportOllamaModel = "mistral"
    sync.handleSettingChanged(.fileImportOllamaModel, settings: settings)
    #expect(recorder.scheduled.isEmpty, "evicted the model dictation still selects")
  }

  /// An import that FOLLOWS dictation moves with it, and the shared previous model is
  /// evicted once, not once per tracker.
  @Test("a following import evicts the shared previous model exactly once")
  func followingImportEvictsOnce() {
    let recorder = swap(
      from: "mistral", to: "llama3",
      catalog: [catalogRow("mistral", isRemote: false), catalogRow("llama3", isRemote: false)])
    #expect(recorder.scheduled == ["mistral"])
  }

  // MARK: - Suppression

  @Test("switching away from a PROVEN REMOTE model schedules zero evictions")
  func remotePreviousIsSuppressed() {
    let recorder = swap(
      from: "gpt-oss:120b-cloud", to: "mistral",
      catalog: [
        catalogRow("gpt-oss:120b-cloud", isRemote: true),
        catalogRow("mistral", isRemote: false),
      ])
    #expect(recorder.scheduled.isEmpty)
  }

  /// The skip must ADVANCE the tracker, not defer. Leaving it pinned at the
  /// remote name would re-ask the same question on every later settings change
  /// and could evict it later from a different path.
  @Test("a remote skip advances the tracker, so a second reconcile asks nothing more")
  func remoteSkipAdvancesTracker() {
    var lookups = 0
    let catalog = [
      catalogRow("gpt-oss:120b-cloud", isRemote: true),
      catalogRow("mistral", isRemote: false),
    ]
    let (sync, settings, recorder) = makeSync(catalog: catalog, lookupCounter: { lookups += 1 })
    settings.llmProvider = .ollama
    settings.ollamaModel = "gpt-oss:120b-cloud"
    sync.applyInitialSettings(settings)

    settings.ollamaModel = "mistral"
    sync.handleSettingChanged(.ollamaModel, settings: settings)
    let afterFirst = lookups
    #expect(recorder.scheduled.isEmpty)

    // Same value again: `pre == new` now, so the guard returns before any
    // lookup. If the tracker had NOT advanced, `pre` would still be the remote
    // name and this would look the model up again.
    sync.handleSettingChanged(.ollamaModel, settings: settings)
    #expect(lookups == afterFirst, "the tracker did not advance past the skipped remote model")
    #expect(recorder.scheduled.isEmpty)
  }

  // MARK: - Positive controls (an implementation that skips everything fails these)

  @Test("a PROVEN LOCAL previous model still schedules exactly one eviction")
  func localPreviousStillEvicts() {
    let recorder = swap(
      from: "llama3.2", to: "mistral",
      catalog: [
        catalogRow("llama3.2", isRemote: false),
        catalogRow("mistral", isRemote: false),
      ])
    #expect(recorder.scheduled == ["llama3.2"])
  }

  /// Unknown is fail-OPEN, and deliberately the opposite default from warm-up.
  /// A model absent from the catalog may well be resident in local VRAM, and
  /// leaving it there is the #286 Bluetooth-audio regression. One needless
  /// local request is the cheaper mistake.
  @Test("an UNKNOWN previous model still schedules exactly one eviction")
  func unknownPreviousStillEvicts() {
    let recorder = swap(from: "not-in-catalog", to: "mistral", catalog: [])
    #expect(recorder.scheduled == ["not-in-catalog"])
  }

  // MARK: - The lookup must ask about the PREVIOUS model

  /// The decision is about what is being unloaded, never what is being armed.
  /// Asking about `new` would suppress eviction of a real local model whenever
  /// the user switched TO a cloud one, leaving it resident.
  @Test("a local previous model is evicted even when the NEW model is remote")
  func localPreviousEvictedWhenNewIsRemote() {
    let recorder = swap(
      from: "llama3.2", to: "gpt-oss:120b-cloud",
      catalog: [
        catalogRow("llama3.2", isRemote: false),
        catalogRow("gpt-oss:120b-cloud", isRemote: true),
      ])
    #expect(recorder.scheduled == ["llama3.2"])
  }

  // MARK: - No-op paths

  @Test("initial seeding performs no eviction")
  func seedingDoesNotEvict() {
    let (sync, settings, recorder) = makeSync(
      catalog: [catalogRow("llama3.2", isRemote: false)])
    settings.llmProvider = .ollama
    settings.ollamaModel = "llama3.2"
    sync.applyInitialSettings(settings)
    #expect(recorder.scheduled.isEmpty)
  }

  @Test("selecting the same effective model performs no eviction")
  func sameModelDoesNotEvict() {
    let recorder = swap(
      from: "llama3.2", to: "llama3.2",
      catalog: [catalogRow("llama3.2", isRemote: false)])
    #expect(recorder.scheduled.isEmpty)
  }

  // MARK: - The pure lookup itself

  @Test("canonical matching treats name and name:latest as one model")
  func canonicalMatching() {
    let catalog = [catalogRow("llama3.2:latest", isRemote: false)]
    #expect(PipelineSettingsSync.ollamaRemoteness(of: "llama3.2", in: catalog) == false)
    #expect(PipelineSettingsSync.ollamaRemoteness(of: "llama3.2:latest", in: catalog) == false)

    let remoteCatalog = [catalogRow("deepseek-v4-flash", isRemote: true)]
    #expect(
      PipelineSettingsSync.ollamaRemoteness(of: "deepseek-v4-flash:latest", in: remoteCatalog)
        == true)
  }

  /// `nil` is a THIRD answer, not a synonym for local. The callers branch on
  /// `== true` precisely so this stays distinguishable.
  @Test("an absent model returns nil, distinct from a proven-local false")
  func absentReturnsNil() {
    #expect(PipelineSettingsSync.ollamaRemoteness(of: "anything", in: []) == nil)
    #expect(
      PipelineSettingsSync.ollamaRemoteness(
        of: "absent", in: [catalogRow("present", isRemote: false)]) == nil)
    #expect(
      PipelineSettingsSync.ollamaRemoteness(
        of: "present", in: [catalogRow("present", isRemote: false)]) == false)
  }

  // MARK: - The production wiring

  /// The composition root passes `liveOllamaRemotenessLookup(setup.ollamaSetup)`,
  /// so this is the link between the live catalog and the decision.
  ///
  /// SCOPE, stated because the obvious reading overclaims it: this proves the
  /// closure reaches a real `OllamaSetupService` and answers `nil` — the
  /// fail-open direction — for a catalog that has not been populated yet, which
  /// is exactly the app's state before the first `/api/tags` refresh.
  ///
  /// The POPULATED case is covered separately below. Keeping both is the point:
  /// an empty catalog is the app's real state before the first `/api/tags`
  /// refresh, and answering `nil` there is what keeps eviction working.
  @Test("the production lookup reaches a live setup service and fails open when empty")
  func productionLookupFailsOpenOnEmptyCatalog() {
    let service = OllamaSetupService()
    let lookup = PipelineSettingsSync.liveOllamaRemotenessLookup(service)

    #expect(service.downloadedModels.isEmpty, "fixture premise: a fresh service has no rows")
    #expect(lookup("llama3.2") == nil)
    #expect(lookup("gpt-oss:120b-cloud") == nil, "an unrefreshed catalog cannot prove remoteness")
  }

  /// The link the empty-catalog test above CANNOT reach: real facts, in a real
  /// service, arriving at the decision.
  ///
  /// This exists because a mutation replacing `ollamaSetup.downloadedModels`
  /// with `[]` left every other test green — the gap was measured, not assumed,
  /// and closing it needed the `downloadedModelsForTesting` seam.
  @Test("the production lookup reads remoteness from a POPULATED live catalog")
  func productionLookupReadsPopulatedCatalog() {
    let service = OllamaSetupService(
      downloadedModelsForTesting: [
        catalogRow("deepseek-v4-flash:latest", isRemote: true),
        catalogRow("llama3.2:latest", isRemote: false),
      ])
    let lookup = PipelineSettingsSync.liveOllamaRemotenessLookup(service)

    // Canonical matching survives the trip through the live service, and the
    // remote row carries no `-cloud` suffix — the production shape.
    #expect(lookup("deepseek-v4-flash") == true)
    #expect(lookup("llama3.2") == false)
    #expect(lookup("absent") == nil)
  }

  /// Remoteness comes from the row's decoded facts, never from the NAME. A
  /// `-cloud` suffix is explicitly rejected as a classifier (plan §3 Decision
  /// 1) because the one production case, `deepseek-v4-flash:latest`, has none.
  @Test("a name that LOOKS local is remote when the catalog says so, and the reverse")
  func nameIsNeverTheClassifier() {
    #expect(
      PipelineSettingsSync.ollamaRemoteness(
        of: "deepseek-v4-flash:latest",
        in: [catalogRow("deepseek-v4-flash:latest", isRemote: true)]) == true,
      "a hosted model with no -cloud suffix must still read as remote")
    #expect(
      PipelineSettingsSync.ollamaRemoteness(
        of: "my-cloud-notes:7b",
        in: [catalogRow("my-cloud-notes:7b", isRemote: false)]) == false,
      "a LOCAL model whose name contains 'cloud' must not read as remote")
  }
}
