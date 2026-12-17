import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprModelDelivery
import EnviousWisprPipeline
import Foundation

/// Reports, installs and removes the speech engine models on this Mac (#4578).
///
/// One app-owned instance, built by the bootstrapper. Settings, Setup and the jobs that need a
/// speech engine reach the models through it instead of each asking a delivery handle or a
/// setup service on its own. It owns no bytes: the delivery handles, the Whisper setup service
/// and the Parakeet upgrade coordinator stay the owners of their mechanics; this type is the one
/// place that decides which of them a speech-model command or question goes to.
@MainActor
@Observable
final class SpeechModelLibrary {
  /// The Whisper parts the removal command drives, attached once `WhisperDeliveryWiring` has
  /// built them (the wiring needs this library's removal command first).
  struct WhisperParts {
    let setupService: WhisperSetupService
    let migration: WhisperModelMigration
    let removal: WhisperRemovalHook
  }

  /// The answer to a download request: refused, accepted (its end is observed later), or
  /// answered once the attempt ended.
  enum DownloadRequest: Sendable {
    case refused
    case accepted
    case ended(ModelDeliveryController.DeliveryOutcome)
  }

  @ObservationIgnored private let modelDelivery: ModelDeliveryHome
  @ObservationIgnored private var whisper: WhisperParts?
  /// #5414: the two Cohere models.
  let cohere: CohereModels

  /// #4578: Parakeet's removal seams, assigned by the bootstrapper once the engines exist.
  /// `refusal` answers synchronously before any work (dictation, file import, benchmark,
  /// recovery, a meeting); `unloadForRemoval` frees every in-memory copy before the bytes go;
  /// `finishRemoval` lets them load again (a load then finds no install and refuses).
  @ObservationIgnored let parakeetRemoval = ParakeetRemovalHook()
  /// #4578: a Parakeet Remove is running (no second one, no Set up model meanwhile).
  private(set) var isRemovingParakeet = false
  /// #4578: a Parakeet Set up model is running (no second one, no Remove meanwhile).
  private(set) var isInstallingParakeet = false
  /// #4578: the outcome of the last Parakeet Remove pressed, nil after a success.
  private(set) var parakeetRemoveNotice: WhisperRemoveNotice?
  /// #4578: Parakeet bytes are on disk without an install (an interrupted removal), read after
  /// each command, at launch and when Remove a model opens. Remove a model offers to delete them
  /// ("Remove leftover files"); every Parakeet download from the model table is the explicit
  /// install, so a recorded removal never leaves a refused Resume.
  private(set) var parakeetHasLeftovers = false
  /// #4578: Whisper's leftover bytes, the same fact for the dictation Whisper model.
  private(set) var whisperHasLeftovers = false

  /// Parakeet's physical installation (owned Ultra or owned v3 admitted), nil until the first
  /// read settles. Runtime eligibility (rejection, spent budgets) is NOT part of it: retained
  /// admitted bytes stay installed and removable; the upgrade owner decides whether they load.
  private(set) var parakeetInstalled: Bool?
  /// The delivery facts (`ModelDeliveryHome.parakeetState` and `parakeetPresentationRevision`)
  /// the settled answer was read against. The answer counts only while they are current.
  @ObservationIgnored private var parakeetReadKey: ParakeetFactsKey?

  /// Home's Parakeet delivery facts at one instant.
  struct ParakeetFactsKey: Equatable {
    let state: DeliveryState
    let revision: UInt64
  }

  private var currentParakeetKey: ParakeetFactsKey {
    ParakeetFactsKey(
      state: modelDelivery.parakeetState, revision: modelDelivery.parakeetPresentationRevision)
  }
  /// Bumped by every read, so an older read never overwrites a newer one.
  @ObservationIgnored private var parakeetReadGeneration: UInt64 = 0
  @ObservationIgnored private var parakeetRead: Task<Void, Never>?
  /// Told when an installation fact changes (`EngineCoordinator.poke`), so its status and
  /// switch gate re-read without polling.
  @ObservationIgnored var onInstallationChanged: (@MainActor () -> Void)? {
    didSet { cohere.onInstallationChanged = onInstallationChanged }
  }
  /// #5414: told when the person's Remove deleted a model, from any screen. A refused or failed
  /// Remove says nothing.
  @ObservationIgnored var onModelRemoved: (@MainActor (SpeechModelID) -> Void)? {
    didSet { cohere.onModelRemoved = onModelRemoved }
  }
  /// #5414: told when the person pauses a model's download, from any screen. Whisper's download
  /// request answers acceptance only, so this is how a held "Download & use" pick of it learns
  /// that the download ended without the model (#5414 final review).
  @ObservationIgnored var onPersonPausedDownload: (@MainActor (SpeechModelID) -> Void)?

  /// The physical Parakeet read; nil reads the owned Ultra and v3 handles (production). A test
  /// supplies a held read to drive overlapping readers and invalidation.
  @ObservationIgnored private let readParakeetOverride: (@MainActor () async -> Bool)?

  init(
    modelDelivery: ModelDeliveryHome,
    cohere: CohereModels? = nil,
    readParakeetForTesting: (@MainActor () async -> Bool)? = nil
  ) {
    self.modelDelivery = modelDelivery
    self.cohere = cohere ?? CohereModels(delivery: modelDelivery)
    self.readParakeetOverride = readParakeetForTesting
    // #5414: Cohere Remove refuses for the same users of the engine as Parakeet's. Two steps:
    // `?.refusal() ?? .failed` would turn its "nothing refuses" (nil) into a refusal.
    self.cohere.removalRefusal = { [weak self] in
      guard let self else { return .failed }
      return self.parakeetRemoval.refusal()
    }
    // Re-read when Parakeet's delivery or usability may have changed (an admission, a
    // coordinator outcome); removal and install commands refresh on completion themselves.
    modelDelivery.addParakeetUsableObserver { [weak self] in self?.refreshParakeet() }
    observeParakeetDeliveryFacts()
  }

  /// Any change to Parakeet's delivery state or presentation (a transfer, a failure, an upgrade
  /// outcome) makes the settled answer unknown until it is read again, so no reader acts on an
  /// answer that belonged to older delivery facts.
  private func observeParakeetDeliveryFacts() {
    withObservationTracking {
      _ = modelDelivery.parakeetState
      _ = modelDelivery.parakeetPresentationRevision
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.invalidateParakeet()
        self.observeParakeetDeliveryFacts()
      }
    }
  }

  func attachWhisper(_ parts: WhisperParts) {
    whisper = parts
  }

  // MARK: - Installation facts

  /// The settled installation fact, or nil while unknown. Whisper's comes from its setup owner;
  /// a model mid-removal counts as not installed (no new dictation during a removal drain).
  ///
  /// For a family with several models: whether any of them is installed, nil while none is known
  /// to be and one is still unknown.
  func installedSnapshot(_ engine: ASRBackendType) -> Bool? {
    let answers = SpeechModelID.allCases.filter { $0.family == engine }
      .map { installedSnapshot(model: $0) }
    if answers.contains(true) { return true }
    return answers.contains(nil) ? nil : false
  }

  func installedSnapshot(model: SpeechModelID) -> Bool? {
    switch model {
    case .parakeet:
      // Like Whisper: no new job starts on a model being removed.
      if isRemovingParakeet { return false }
      // An answer read against older delivery facts is unknown now, in this same turn.
      guard let installed = parakeetInstalled, parakeetReadKey == currentParakeetKey else {
        return nil
      }
      return installed
    case .whisper:
      guard let setup = whisper?.setupService else { return nil }
      if setup.isRemoving { return false }
      switch setup.setupState {
      case .checking: return nil
      case .ready: return true
      default: return false
      }
    case .cohereLarge, .cohereSmall:
      return cohere.installed(model)
    }
  }

  /// The installation fact, read fresh when the snapshot is unknown. Never guesses "missing"
  /// from an unknown answer: it awaits the read.
  func freshInstalled(_ engine: ASRBackendType) async -> Bool {
    for model in SpeechModelID.allCases where model.family == engine {
      if await freshInstalled(model: model) { return true }
    }
    return false
  }

  func freshInstalled(model: SpeechModelID) async -> Bool {
    if let known = installedSnapshot(model: model) { return known }
    switch model {
    case .parakeet:
      // Join the read in flight (never start a competing one); when a newer read replaced it,
      // wait for that one, until a current answer settles. Unknown never becomes false.
      if parakeetRead == nil { refreshParakeet() }
      while true {
        if let known = installedSnapshot(model: SpeechModelID.parakeet) { return known }
        guard let read = parakeetRead else {
          refreshParakeet()
          continue
        }
        await read.value
      }
    case .whisper:
      await whisper?.setupService.forceDetectState()
      return installedSnapshot(model: SpeechModelID.whisper) ?? false
    case .cohereLarge, .cohereSmall:
      return await cohere.freshInstalled(model)
    }
  }

  /// #4578 §3.9: the `app.launched` value `speech_models_installed`: which speech models are
  /// installed when both settled answers are already known at emit time, or nil (the property is
  /// omitted, never guessed). Read at once, so the launch row keeps its timing.
  func launchInstalledLabel() -> String? {
    var installed: Set<SpeechModelID> = []
    for model in SpeechModelID.allCases {
      guard let answer = installedSnapshot(model: model) else { return nil }
      if answer { installed.insert(model) }
    }
    return Self.launchLabel(installed)
  }

  /// The closed `speech_models_installed` vocabulary. The four values from before Cohere keep
  /// their meaning when no Cohere model is installed; each installed Cohere model is added as
  /// `+cohere-large` or `+cohere-small` (#5414).
  nonisolated static func launchLabel(_ installed: Set<SpeechModelID>) -> String {
    let base =
      switch (installed.contains(.parakeet), installed.contains(.whisper)) {
      case (true, true): "both"
      case (true, false): "parakeet"
      case (false, true): "whisper"
      case (false, false): "none"
      }
    let cohere = SpeechModelID.allCases.filter { $0.family == .cohere && installed.contains($0) }
    return ([base] + cohere.map(\.rawValue)).joined(separator: "+")
  }

  /// The set of engines installed now, each read fresh when unknown.
  func freshInstalledEngines() async -> Set<ASRBackendType> {
    var installed: Set<ASRBackendType> = []
    for engine in SpeechModelID.families where await freshInstalled(engine) {
      installed.insert(engine)
    }
    return installed
  }

  /// The delivery facts changed: the settled answer is unknown until the new read lands.
  func invalidateParakeet() {
    parakeetInstalled = nil
    refreshParakeet()
  }

  /// Whether `job` may start on `requested` now (the `SpeechJobAdmission` rule over fresh
  /// facts). The one call every job's owner makes before it records, loads or warms.
  func admits(_ job: SpeechJobAdmission.Job, requested: ASRBackendType) async -> Bool {
    let installed: Set<ASRBackendType> = await freshInstalled(requested) ? [requested] : []
    return SpeechJobAdmission.decide(job, requested: requested, installed: installed)
      == .use(requested)
  }

  /// The same decision for one model (#5414): a family with another size installed does not admit
  /// a job that asks for this one.
  func admits(_ job: SpeechJobAdmission.Job, model requested: SpeechModelID) async -> Bool {
    let family = requested.family
    let installed: Set<ASRBackendType> = await freshInstalled(model: requested) ? [family] : []
    return SpeechJobAdmission.decide(job, requested: family, installed: installed) == .use(family)
  }

  /// Starts a Parakeet read. The launch migration of a donor copy is joined first, so an
  /// install that exists only as the older shared copy is read after it has been adopted.
  func refreshParakeet() {
    parakeetReadGeneration &+= 1
    let generation = parakeetReadGeneration
    let delivery = modelDelivery
    let override = readParakeetOverride
    let startKey = currentParakeetKey
    parakeetRead = Task { [weak self] in
      let installed: Bool
      if let override {
        installed = await override()
      } else {
        await delivery.awaitLaunchMigration()
        let ultra = await delivery.parakeetHandle?.isAdmitted() ?? false
        let v3 = await delivery.parakeetRetiredV3Handle?.isAdmitted() ?? false
        installed = ultra || v3
      }
      // A newer read (an invalidation) owns the answer now; this one publishes nothing.
      guard let self, generation == self.parakeetReadGeneration else { return }
      self.parakeetRead = nil
      // The delivery facts changed while this read ran: it describes neither; publish nothing
      // (the facts observation, or a waiting reader, starts the read for the new facts).
      guard self.currentParakeetKey == startKey else { return }
      self.parakeetReadKey = startKey
      let changed = installed != self.parakeetInstalled
      self.parakeetInstalled = installed
      if changed { self.onInstallationChanged?() }
    }
  }

  // MARK: - Delivery facts

  /// Whether this engine's delivery kill switch allows a download now, read fresh.
  func isDeliveryEnabled(_ engine: ASRBackendType) -> Bool {
    isDeliveryEnabled(model: SpeechModelID.defaultModel(of: engine))
  }

  func isDeliveryEnabled(model: SpeechModelID) -> Bool {
    switch model {
    case .parakeet: modelDelivery.parakeetHandle?.isEnabled() ?? false
    case .whisper: modelDelivery.whisperHandle?.isEnabled() ?? false
    case .cohereLarge, .cohereSmall: cohere.isDeliveryEnabled(model)
    }
  }

  // MARK: - Commands

  /// Starts this engine's download through the same door Settings uses. Parakeet answers once
  /// the attempt ended; Whisper's task answers acceptance only.
  func requestDownload(_ engine: ASRBackendType) async -> DownloadRequest {
    await requestDownload(model: SpeechModelID.defaultModel(of: engine))
  }

  func requestDownload(model: SpeechModelID) async -> DownloadRequest {
    switch model {
    case .parakeet:
      // #4578: Setup's choice is the person's explicit install (it also undoes a removal).
      guard let attempt = installParakeet() else { return .refused }
      switch await attempt.value {
      case .refused: return .refused
      case .attempted(let outcome): return .ended(outcome)
      }
    case .whisper:
      guard let setupService = whisper?.setupService else { return .refused }
      return await setupService.downloadModel().value ? .accepted : .refused
    case .cohereLarge, .cohereSmall:
      return await cohere.download(model)
    }
  }

  func cancelDownload(_ engine: ASRBackendType) {
    cancelDownload(model: SpeechModelID.defaultModel(of: engine))
  }

  func cancelDownload(model: SpeechModelID) {
    switch model {
    case .parakeet: modelDelivery.cancelParakeetDownload()
    case .whisper: whisper?.setupService.cancelDownload()
    case .cohereLarge, .cohereSmall: cohere.cancelDownload(model)
    }
    onPersonPausedDownload?(model)
  }

  // MARK: - Parakeet commands

  /// #4578: Set up model for Parakeet: records that it is wanted again and downloads it.
  /// Refused while a Remove runs.
  @discardableResult
  func installParakeet() -> Task<ParakeetDownloadAnswer, Never>? {
    guard !isRemovingParakeet, !isInstallingParakeet else { return nil }
    guard let attempt = modelDelivery.installParakeetExplicitly() else { return nil }
    parakeetRemoveNotice = nil
    isInstallingParakeet = true
    return Task { [weak self] in
      let answer = await attempt.value
      self?.isInstallingParakeet = false
      self?.invalidateParakeet()
      return answer
    }
  }

  /// #4578: Remove for Parakeet. Refusals are synchronous and change nothing. Then, under one
  /// engine-mutation claim: record the removal (persisted before anything else; a failure
  /// refuses), stop every transfer, free every in-memory copy, delete both owned copies, then
  /// let holders load again. Neither engine pick changes. The FluidAudio donor is never touched.
  @discardableResult
  func removeParakeet() -> Task<Void, Never>? {
    parakeetRemoveNotice = nil
    if let refusal = parakeetRemoval.refusal() {
      parakeetRemoveNotice = refusal
      return nil
    }
    guard !isRemovingParakeet, !isInstallingParakeet else { return nil }
    isRemovingParakeet = true
    // Every job reads "not installed" from this turn on (installedSnapshot), and the engine
    // coordinator re-reads its status now, not when the bytes are gone.
    onInstallationChanged?()
    return Task { [weak self] in
      guard let self else { return }
      let scope = self.modelDelivery.engineMutationScope
      let outcome = await scope.withClaim(site: "parakeetRemove") { () async -> Bool in
        await self.runParakeetRemoval()
      }
      var removed = false
      if case .completed(let done) = outcome { removed = done }
      if removed { self.onModelRemoved?(.parakeet) }
      self.parakeetHasLeftovers = await self.modelDelivery.parakeetHasLeftovers()
      self.isRemovingParakeet = false
      self.parakeetRemoveNotice = removed ? nil : .failed
      self.onInstallationChanged?()
      // The delivery facts may not move for a v3-only removal: read again now.
      self.invalidateParakeet()
    }
  }

  private func runParakeetRemoval() async -> Bool {
    // No delivery handle (the bundled manifest failed to load, or storage is unavailable): no
    // owned copy can be named, so nothing is recorded, unloaded or reported as removed.
    guard modelDelivery.parakeetHandle != nil || modelDelivery.parakeetRetiredV3Handle != nil,
      let upgrade = modelDelivery.parakeetUpgrade
    else { return false }
    await parakeetRemoval.settleLoad()
    do {
      try await upgrade.recordRemovalByUser()
    } catch {
      return false
    }
    guard await parakeetRemoval.unloadForRemoval() else {
      // Nothing was deleted. The removal stays recorded (only Set up model records "wanted"):
      // the bytes stay unused until Remove is pressed again or Set up model.
      await parakeetRemoval.finishRemoval()
      return false
    }
    let removed = await modelDelivery.removeParakeetCopies()
    await parakeetRemoval.finishRemoval()
    return removed
  }

  /// #4578: reads whether any model's bytes remain without an install (launch, and each time
  /// Remove a model opens).
  func refreshLeftovers() async {
    parakeetHasLeftovers = await modelDelivery.parakeetHasLeftovers()
    whisperHasLeftovers = await modelDelivery.whisperHasLeftovers()
    await cohere.refreshLeftovers()
  }

  /// The models whose files remain on this Mac without an install, as last read.
  var leftovers: Set<SpeechModelID> {
    var models = cohere.leftovers
    if parakeetHasLeftovers { models.insert(.parakeet) }
    if whisperHasLeftovers { models.insert(.whisper) }
    return models
  }

  /// The Whisper setup service's Remove action over `library`, held weakly. nil is success, so a
  /// gone library fails explicitly instead of through `?? .failed` (which would turn a completed
  /// removal into a failure).
  static func whisperRemoveAction(_ library: SpeechModelLibrary)
    -> @MainActor () async -> WhisperRemoveNotice?
  {
    { [weak library] in
      guard let library else { return .failed }
      return await library.removeWhisperModel()
    }
  }

  /// Remove: record the decline, stop any fetch, unload the engine, then delete. The
  /// dictation-in-flight refusal already happened in the presentation layer
  /// (`WhisperSetupService.removeModel`).
  func removeWhisperModel() async -> WhisperRemoveNotice? {
    guard let handle = modelDelivery.whisperHandle, let whisper else { return .failed }
    guard whisper.migration.decline(.dictation) == .done else { return .failed }
    await handle.cancelActiveFetch()
    await whisper.removal.unloadForRemoval()
    let removed = await handle.remove()
    if removed { onModelRemoved?(.whisper) }
    await whisper.removal.finishRemoval()
    whisperHasLeftovers = await modelDelivery.whisperHasLeftovers()
    return removed ? nil : .failed
  }
}

/// #4578: Parakeet Remove's seams into the engines, assigned by the bootstrapper.
@MainActor final class ParakeetRemovalHook {
  /// Why Remove must not run now, or nil. Synchronous, before any work.
  var refusal: @MainActor () -> WhisperRemoveNotice? = { .failed }
  /// #4859: awaited FIRST, before the removal is recorded, so a load that is running finishes
  /// before anything is recorded or deleted; a quit during the wait leaves nothing recorded and
  /// the model intact. Nothing may suspend between its return and the record step.
  var settleLoad: @MainActor () async -> Void = {}
  /// Frees every in-memory Parakeet copy; true when none stays loaded. Awaited BEFORE the
  /// deletion; false stops the removal before any byte is deleted.
  var unloadForRemoval: @MainActor () async -> Bool = { true }
  /// Awaited AFTER the deletion, whatever its result.
  var finishRemoval: @MainActor () async -> Void = {}
}
