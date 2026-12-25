import EnviousWisprCore
import EnviousWisprModelDelivery
import Foundation

/// Everything that decides WHICH local polish process runs (#4473).
///
/// Two requests with equal specs want the same process, so the coordinator leaves a resident
/// server alone; any difference (another engine, another model, other bytes, another draft
/// model, another context size, other flags) is a different process and the old one stops
/// first. Equality covers every field and nothing else: the private socket and bearer of one
/// spawn, the readiness budget and the renderer are execution details and live outside this
/// type.
public struct LocalPolishLaunchSpec: Sendable, Equatable {
  /// Which engine binary serves the model.
  public enum EngineKind: Sendable, Equatable {
    case llamaServer
    /// The EnviousDecode helper (`envious-decode`), which serves a polish model with its
    /// draft model.
    case enviousDecode
  }

  public let engineKind: EngineKind
  /// The logical model the work means.
  public let modelID: LocalPolishModelID
  /// The registration whose admitted bytes are served.
  public let artifactIdentity: ModelIdentity
  public let serverBinaryURL: URL
  public let modelURL: URL
  public let contextTokens: Int
  /// Extra launch arguments appended after the standard set.
  public let extraArguments: [String]
  /// The draft model an engine loads beside the polish model, and the registration whose
  /// admitted bytes it is. Both nil for an engine that loads one model.
  public let draftModelURL: URL?
  public let draftArtifactIdentity: ModelIdentity?

  public init(
    engineKind: EngineKind, modelID: LocalPolishModelID, artifactIdentity: ModelIdentity,
    serverBinaryURL: URL, modelURL: URL, contextTokens: Int, extraArguments: [String],
    draftModelURL: URL? = nil, draftArtifactIdentity: ModelIdentity? = nil
  ) {
    self.engineKind = engineKind
    self.modelID = modelID
    self.artifactIdentity = artifactIdentity
    self.serverBinaryURL = serverBinaryURL
    self.modelURL = modelURL
    self.contextTokens = contextTokens
    self.extraArguments = extraArguments
    self.draftModelURL = draftModelURL
    self.draftArtifactIdentity = draftArtifactIdentity
  }
}
