import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprModelDelivery
@testable import EnviousWisprPipeline

/// A Cohere backend with no model on this Mac, for a composition that never loads Cohere.
func makeCohereBackendWithoutModel() -> LiveTranscribeCppCohereBackend {
  LiveTranscribeCppCohereBackend(
    driver: LiveCohereExecutorDriver(), initialModel: .cohereSmall,
    admittedModelPath: { _ in nil }, modelIdentities: [:], initiallyParked: true)
}

/// #5414: the two Cohere models on this Mac.
///
/// **Product Outcome.** When this fails, a person sees a Cohere model as ready that is not on the
/// Mac, removes a model that a dictation is using, or loses one size by removing the other.
@MainActor
@Suite(.tags(.productOutcome))
struct CohereModelsTests {
  /// One size's delivery, scripted.
  @MainActor
  final class FakeDelivery {
    var admitted = false
    /// Complete files an app update left with an old marker.
    var staleMarker = false
    var outcome: ModelDeliveryController.DeliveryOutcome = .admitted
    var removeSucceeds = true
    /// Files on disk without an install (a removal or download that stopped part way).
    var leftovers = false
    var events: [String] = []

    var port: CohereModels.Port {
      CohereModels.Port(
        isEnabled: { true },
        isAdmitted: { self.admitted },
        isAdmittedAtLaunch: {
          if self.staleMarker { self.admitted = true }
          return self.admitted
        },
        ensureAvailable: {
          self.events.append("download")
          if self.outcome == .admitted { self.admitted = true }
          return self.outcome
        },
        cancel: { self.events.append("cancel") },
        remove: {
          self.events.append("remove")
          if self.removeSucceeds {
            self.admitted = false
            self.leftovers = false
          }
          return self.removeSucceeds
        },
        observe: { _ in },
        hasLeftovers: { !self.admitted && self.leftovers })
    }
  }

  private let large = FakeDelivery()
  private let small = FakeDelivery()

  private func makeModels(scope: EngineMutationScope = .alwaysAllowedForTesting) -> CohereModels {
    let models = CohereModels(
      ports: [.cohereLarge: large.port, .cohereSmall: small.port], engineMutationScope: scope)
    models.removalRefusal = { nil }
    return models
  }

  @Test("each size has its own installed answer")
  func sizesAreSeparate() async {
    small.admitted = true
    let models = makeModels()
    #expect(await models.freshInstalled(.cohereSmall))
    #expect(await models.freshInstalled(.cohereLarge) == false)
    #expect(large.events.isEmpty && small.events.isEmpty, "reading never downloads")
  }

  @Test("a model an app update left with an old marker is ready again without a press")
  func updateKeepsTheModel() async {
    large.staleMarker = true
    let models = makeModels()
    #expect(await models.freshInstalled(.cohereLarge))
    #expect(await models.freshInstalled(.cohereSmall) == false)
    #expect(large.events.isEmpty)
  }

  @Test("a finished download reads as installed at once")
  func downloadInstalls() async {
    let models = makeModels()
    #expect(await models.freshInstalled(.cohereLarge) == false)
    guard case .ended(.admitted) = await models.download(.cohereLarge) else {
      Issue.record("the download must end admitted")
      return
    }
    #expect(models.installed(.cohereLarge) == true)
    #expect(await models.freshInstalled(.cohereSmall) == false)
  }

  @Test("Remove frees the model from memory before it deletes the file")
  func removeOrder() async {
    large.admitted = true
    small.admitted = true
    let models = makeModels()
    #expect(await models.freshInstalled(.cohereLarge))
    models.unloadForRemoval = { model in
      #expect(model == .cohereLarge)
      self.large.events.append("unload")
    }
    var reported: [SpeechModelID] = []
    models.onModelRemoved = { reported.append($0) }
    let task = models.remove(.cohereLarge)
    #expect(reported.isEmpty, "nothing is deleted yet")
    #expect(models.installed(.cohereLarge) == false, "no job may start on a model being removed")
    await task?.value
    #expect(large.events == ["cancel", "unload", "remove"])
    #expect(reported == [.cohereLarge])
    #expect(models.installed(.cohereLarge) == false)
    #expect(await models.freshInstalled(.cohereSmall), "the other size stays")
    #expect(small.events.isEmpty)
  }

  @Test("Remove does nothing while a dictation runs")
  func removeRefusal() async {
    large.admitted = true
    let models = makeModels()
    #expect(await models.freshInstalled(.cohereLarge))
    models.removalRefusal = { .refusedDictationInFlight }
    models.onModelRemoved = { _ in Issue.record("a refused Remove deleted nothing") }
    #expect(models.remove(.cohereLarge) == nil)
    #expect(models.facts[.cohereLarge]?.removeNotice == .refusedDictationInFlight)
    #expect(models.installed(.cohereLarge) == true)
    #expect(large.events.isEmpty)
  }

  @Test("a Remove that fails keeps the model and says so")
  func removeFailure() async {
    large.admitted = true
    large.removeSucceeds = false
    let models = makeModels()
    #expect(await models.freshInstalled(.cohereLarge))
    models.onModelRemoved = { _ in Issue.record("a failed Remove deleted nothing") }
    await models.remove(.cohereLarge)?.value
    #expect(models.installed(.cohereLarge) == true)
    #expect(models.facts[.cohereLarge]?.removeNotice == .failed)
  }

  /// 2.6.3's "Remove leftover files" (#4578), for the Cohere sizes too.
  @Test("files a stopped removal left are read per size, and Remove clears them")
  func leftovers() async throws {
    small.leftovers = true
    let models = makeModels()
    #expect(models.leftovers.isEmpty, "nothing is read before the first refresh")
    await models.refreshLeftovers()
    #expect(models.leftovers == [.cohereSmall])
    large.admitted = true
    large.leftovers = true
    await models.refreshLeftovers()
    #expect(models.leftovers == [.cohereSmall], "an installed size has no leftovers")
    let removal = try #require(models.remove(.cohereSmall))
    await removal.value
    #expect(small.events == ["cancel", "remove"])
    #expect(models.leftovers.isEmpty, "Remove deletes the leftover files and reads again")
  }

  @Test("the active size follows the engine switch and names other engines by their family")
  func activeSize() {
    let size = ActiveCohereSize(selected: .cohereLarge)
    #expect(size.activeModel(family: .cohere) == .cohereLarge)
    #expect(size.activeModel(family: .whisper) == .whisper)
    size.record(.cohereSmall)
    #expect(size.activeModel(family: .cohere) == .cohereSmall)
    #expect(size.activeModel(family: .parakeet) == .parakeet)
  }
}
