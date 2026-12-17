import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprModelDelivery
import EnviousWisprPipeline
import Foundation

/// #5414: the two Cohere models on this Mac: whether each is installed, its download, and its
/// removal. Owned by `SpeechModelLibrary`, which is the door every caller uses.
///
/// Nothing here starts a download by itself. Launch accepts a complete model again after an app
/// update changed its manifest; a model left half removed stays absent until the person
/// downloads it again.
@MainActor
@Observable
final class CohereModels {
  /// The delivery calls one size needs. Production wraps its `DeliveredModelHandle`; a test
  /// supplies its own.
  struct Port {
    let isEnabled: @MainActor () -> Bool
    let isAdmitted: @MainActor () async -> Bool
    /// The first read of a launch. Only that one: it publishes delivery states, and a read that
    /// follows a state must not start it again.
    let isAdmittedAtLaunch: @MainActor () async -> Bool
    let ensureAvailable: @MainActor () async -> ModelDeliveryController.DeliveryOutcome
    let cancel: @MainActor () async -> Void
    let remove: @MainActor () async -> Bool
    let observe: @MainActor (@escaping @MainActor @Sendable (DeliveryState) -> Void) -> Void
    /// Files of this size remain although it is not installed (`hasLeftoverBytes`).
    var hasLeftovers: @MainActor () async -> Bool = { false }

    static func live(_ handle: DeliveredModelHandle) -> Port {
      Port(
        isEnabled: { handle.isEnabled() },
        isAdmitted: { await handle.isAdmitted() },
        isAdmittedAtLaunch: { await handle.isAdmittedAtLaunch() },
        ensureAvailable: { await handle.ensureAvailable() },
        cancel: { await handle.cancelActiveFetch() },
        remove: { await handle.remove() },
        observe: { handle.observeState($0) },
        hasLeftovers: { await handle.hasLeftoverBytes() })
    }
  }

  /// One size's facts.
  struct Facts: Equatable {
    /// Nil until the first read settles.
    var installed: Bool?
    var delivery: DeliveryState = .notReady
    var isRemoving = false
    /// The outcome of the last Remove pressed, nil after a success.
    var removeNotice: WhisperRemoveNotice?
  }

  static let models: [SpeechModelID] = SpeechModelID.allCases.filter { $0.family == .cohere }

  private(set) var facts: [SpeechModelID: Facts] = [:]
  /// The sizes whose files remain without an install, as last read (`refreshLeftovers`).
  private(set) var leftovers: Set<SpeechModelID> = []
  @ObservationIgnored private let ports: [SpeechModelID: Port]
  @ObservationIgnored private let engineMutationScope: EngineMutationScope
  /// Bumped by every install read and by each settled removal, so an older read publishes nothing.
  @ObservationIgnored private var readGeneration: [SpeechModelID: UInt64] = [:]
  @ObservationIgnored private var reads: [SpeechModelID: Task<Void, Never>] = [:]

  @ObservationIgnored var onInstallationChanged: (@MainActor () -> Void)?
  @ObservationIgnored var onModelRemoved: (@MainActor (SpeechModelID) -> Void)?
  /// Why Remove must not run now, or nil. Synchronous, before any work. Fails closed until the
  /// library assigns it.
  @ObservationIgnored var removalRefusal: @MainActor () -> WhisperRemoveNotice? = { .failed }
  /// Frees every in-memory copy of this model before its file is deleted.
  @ObservationIgnored var unloadForRemoval: @MainActor (SpeechModelID) async -> Void = { _ in }
  /// After the deletion, successful or not: the copies `unloadForRemoval` closed may load again.
  @ObservationIgnored var finishRemoval: @MainActor () async -> Void = {}

  init(ports: [SpeechModelID: Port], engineMutationScope: EngineMutationScope) {
    self.ports = ports
    self.engineMutationScope = engineMutationScope
    for model in Self.models {
      facts[model] = Facts(installed: ports[model] == nil ? false : nil)
      ports[model]?.observe { [weak self] state in self?.apply(state, to: model) }
      refresh(model, atLaunch: true)
    }
  }

  convenience init(delivery: ModelDeliveryHome) {
    var ports: [SpeechModelID: Port] = [:]
    if let handle = delivery.cohereLargeHandle { ports[.cohereLarge] = .live(handle) }
    if let handle = delivery.cohereSmallHandle { ports[.cohereSmall] = .live(handle) }
    self.init(ports: ports, engineMutationScope: delivery.engineMutationScope)
  }

  // MARK: - Facts

  /// Nil while unknown. A model being removed counts as not installed, so no job starts on it.
  func installed(_ model: SpeechModelID) -> Bool? {
    guard let facts = facts[model] else { return false }
    return facts.isRemoving ? false : facts.installed
  }

  func freshInstalled(_ model: SpeechModelID) async -> Bool {
    while true {
      if let known = installed(model) { return known }
      if reads[model] == nil { refresh(model) }
      guard let read = reads[model] else { return false }
      await read.value
    }
  }

  func isDeliveryEnabled(_ model: SpeechModelID) -> Bool {
    ports[model]?.isEnabled() ?? false
  }

  private func refresh(_ model: SpeechModelID, atLaunch: Bool = false) {
    guard let port = ports[model] else { return }
    let generation = (readGeneration[model] ?? 0) &+ 1
    readGeneration[model] = generation
    reads[model] = Task { [weak self] in
      let installed = await atLaunch ? port.isAdmittedAtLaunch() : port.isAdmitted()
      guard let self, self.readGeneration[model] == generation else { return }
      self.reads[model] = nil
      self.setInstalled(installed, for: model)
    }
  }

  private func setInstalled(_ installed: Bool, for model: SpeechModelID) {
    guard facts[model]?.installed != installed else { return }
    facts[model]?.installed = installed
    onInstallationChanged?()
  }

  private func apply(_ state: DeliveryState, to model: SpeechModelID) {
    facts[model]?.delivery = state
    switch state {
    case .admitted:
      // Supersedes a read that started before the model landed.
      readGeneration[model, default: 0] &+= 1
      reads[model] = nil
      setInstalled(true, for: model)
    case .notReady, .cancelled, .failed:
      refresh(model)
    case .preparing, .downloading, .verifying:
      break
    }
  }

  // MARK: - Commands

  /// The person's explicit Download. Answers once the attempt ended.
  func download(_ model: SpeechModelID) async -> SpeechModelLibrary.DownloadRequest {
    guard let port = ports[model], port.isEnabled(), facts[model]?.isRemoving != true else {
      return .refused
    }
    facts[model]?.removeNotice = nil
    let outcome = await port.ensureAvailable()
    // The outcome can arrive before the state stream says "admitted": the caller that switches
    // to the model next must read it as installed.
    if outcome == .admitted { apply(.admitted, to: model) }
    return .ended(outcome)
  }

  /// Starts `download(_:)` without waiting for its end. Answers false when the press is refused:
  /// delivery is off, the model is already installed, or a removal or a download is running.
  func pressDownload(_ model: SpeechModelID) -> Bool {
    guard let port = ports[model], port.isEnabled(), let facts = facts[model], !facts.isRemoving,
      facts.installed != true
    else { return false }
    switch facts.delivery {
    case .preparing, .downloading, .verifying, .admitted: return false
    case .notReady, .cancelled, .failed: break
    }
    Task { await download(model) }
    return true
  }

  func cancelDownload(_ model: SpeechModelID) {
    guard let port = ports[model] else { return }
    Task { await port.cancel() }
  }

  /// Remove: refuse while the engine may be in use, else stop a download, free the model from
  /// memory and delete it, under one engine-mutation claim. The saved selection never changes.
  @discardableResult
  func remove(_ model: SpeechModelID) -> Task<Void, Never>? {
    guard let port = ports[model], facts[model]?.isRemoving != true else { return nil }
    facts[model]?.removeNotice = nil
    if let refusal = removalRefusal() {
      facts[model]?.removeNotice = refusal
      return nil
    }
    facts[model]?.isRemoving = true
    onInstallationChanged?()
    return Task { [weak self] in
      guard let self else { return }
      let outcome = await self.engineMutationScope.withClaim(site: "cohereRemove") {
        () async -> Bool in
        await port.cancel()
        await self.unloadForRemoval(model)
        let removed = await port.remove()
        await self.finishRemoval()
        return removed
      }
      var removed = false
      if case .completed(let done) = outcome { removed = done }
      if removed { self.onModelRemoved?(model) }
      let stillInstalled = await port.isAdmitted()
      self.readGeneration[model, default: 0] &+= 1
      self.reads[model] = nil
      self.facts[model]?.installed = stillInstalled
      self.facts[model]?.isRemoving = false
      self.facts[model]?.removeNotice = removed ? nil : .failed
      await self.refreshLeftovers()
      self.onInstallationChanged?()
    }
  }

  /// Reads again which sizes left files on this Mac without an install.
  func refreshLeftovers() async {
    var found: Set<SpeechModelID> = []
    for model in Self.models {
      if let port = ports[model], await port.hasLeftovers() { found.insert(model) }
    }
    leftovers = found
  }
}

/// #5414: which Cohere size the engine holds, readable on the main actor. The engine switch is
/// its only writer, after the backend took the size.
@MainActor
final class ActiveCohereSize {
  private(set) var model: SpeechModelID

  /// Small stands in while Cohere is not the engine; nothing reads it then.
  init(selected: SpeechModelID) {
    model = selected.family == .cohere ? selected : SpeechModelID.defaultModel(of: .cohere)
  }

  func record(_ model: SpeechModelID) { self.model = model }

  /// The active model, from the manager's engine family.
  func activeModel(family: ASRBackendType) -> SpeechModelID {
    family == .cohere ? model : SpeechModelID.defaultModel(of: family)
  }
}
