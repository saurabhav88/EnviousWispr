import EnviousWisprCore
import Foundation
import Observation

/// #3147 PR3, #5414: the speech models a file can run on, read from model delivery's admitted
/// installs, in the shared model list's order. Transcribe again's menu reads `choices`
/// synchronously in a view body, so the async admission reads happen in `refresh()` (when
/// History comes to the front and when a menu opens), never in a body. Never downloads.
@MainActor
@Observable
final class ImportedModelCatalog {
  /// One model the shared list offers on this Mac, and its name there.
  struct Offer: Equatable, Sendable {
    let model: SpeechModelID
    let title: String
  }

  /// Every offered model, installed or not. A Mac with both Parakeet versions lists both.
  private(set) var choices: [ImportedASRChoice] = []

  @ObservationIgnored private let offers: [Offer]
  @ObservationIgnored private let parakeetSelections:
    @MainActor () async -> [ParakeetModelSelection]
  @ObservationIgnored private let fileSelection:
    @MainActor (SpeechModelID) async -> ImportedASRSelection?
  @ObservationIgnored private var refreshTask: Task<Void, Never>?

  /// `fileSelection`: the admitted one-file model (Whisper or a Cohere size) now, or nil.
  init(
    offers: [Offer],
    parakeetSelections: @escaping @MainActor () async -> [ParakeetModelSelection],
    fileSelection: @escaping @MainActor (SpeechModelID) async -> ImportedASRSelection?
  ) {
    self.offers = offers
    self.parakeetSelections = parakeetSelections
    self.fileSelection = fileSelection
  }

  /// Rereads the admitted installs. Concurrent calls share one read.
  func refresh() async {
    if let refreshTask { return await refreshTask.value }
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      self.choices = await self.read()
    }
    refreshTask = task
    await task.value
    refreshTask = nil
  }

  /// What a file run on `model` loads now, or nil when it is not installed. Parakeet is the
  /// newest installed version.
  func selection(for model: SpeechModelID) async -> ImportedASRSelection? {
    switch model {
    case .parakeet:
      return await parakeetSelections().first.map { .parakeet($0, identity: $0.modelIdentity) }
    case .whisper, .cohereLarge, .cohereSmall:
      return await fileSelection(model)
    }
  }

  private func read() async -> [ImportedASRChoice] {
    var result: [ImportedASRChoice] = []
    for offer in offers {
      if offer.model == .parakeet {
        let installed = await parakeetSelections()
        result += installed.map { selection in
          ImportedASRChoice(
            id: "parakeet.\(selection.model.rawValue)", title: selection.model.displayName,
            modelID: .parakeet,
            selection: .parakeet(selection, identity: selection.modelIdentity), isCurrent: false)
        }
        if !installed.isEmpty { continue }
      }
      result.append(
        ImportedASRChoice(
          id: offer.model.rawValue, title: offer.title, modelID: offer.model,
          selection: offer.model == .parakeet ? nil : await fileSelection(offer.model),
          isCurrent: false))
    }
    return result
  }
}
