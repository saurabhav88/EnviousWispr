import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprModelDelivery
import EnviousWisprPipeline
import Foundation

/// Builds the Cohere engine over its two delivered models (#5414). Construction only.
@MainActor
enum CohereDeliveryWiring {
  static func makeBackend(
    modelDelivery: ModelDeliveryHome, initialModel: SpeechModelID, initiallyParked: Bool
  ) -> LiveTranscribeCppCohereBackend {
    var identities: [SpeechModelID: ASRModelIdentity] = [:]
    for model in CohereModels.models {
      identities[model] = identity(of: model, in: modelDelivery)
    }
    return LiveTranscribeCppCohereBackend(
      driver: LiveCohereExecutorDriver(),
      initialModel: initialModel,
      // Fails closed: no admitted file, no load. No repair and no fetch here, as for Whisper.
      admittedModelPath: { [weak modelDelivery] model in
        await Self.admittedPath(of: model, in: modelDelivery)
      },
      modelIdentities: identities,
      scopeOwner: .shared,
      initiallyParked: initiallyParked)
  }

  static func registration(
    of model: SpeechModelID, in home: ModelDeliveryHome
  ) -> DeliveryRegistration? {
    switch model {
    case .cohereLarge: home.cohereLargeRegistration
    case .cohereSmall: home.cohereSmallRegistration
    case .parakeet, .whisper: nil
    }
  }

  static func identity(of model: SpeechModelID, in home: ModelDeliveryHome) -> ASRModelIdentity? {
    registration(of: model, in: home)?.manifest.identity.asrModelIdentity
  }

  static func admittedPath(
    of model: SpeechModelID, in home: ModelDeliveryHome?
  ) async -> String? {
    guard CohereModels.isOffered, let home, let registration = registration(of: model, in: home),
      let file = registration.manifest.resolvedEntrypointPath
    else { return nil }
    let handle = model == .cohereLarge ? home.cohereLargeHandle : home.cohereSmallHandle
    guard await handle?.isAdmitted() == true else { return nil }
    return registration.installDirectory.appendingPathComponent(file).path
  }

  /// The installed Cohere model a file run loads now, or nil.
  static func importSelection(
    of model: SpeechModelID, in home: ModelDeliveryHome?
  ) async -> ImportedASRSelection? {
    guard let home, let identity = identity(of: model, in: home),
      let path = await admittedPath(of: model, in: home)
    else { return nil }
    return .cohere(model, modelFile: URL(fileURLWithPath: path), identity: identity)
  }
}
