/// #5414 §3.1: the speech model a user picks, as opposed to the engine family that runs it.
///
/// The ID is what is chosen and compared; `family` answers how that engine behaves (which
/// driver records it, which manager owns it). `parakeet` means whichever Parakeet model the
/// upgrade owner serves. Raw values are stored in settings, History rows and recovery recordings.
public enum SpeechModelID: String, CaseIterable, Codable, Sendable {
  case parakeet
  case whisper
  case cohereLarge = "cohere-large"
  case cohereSmall = "cohere-small"

  /// Reads a stored choice: a model ID, or the family name that builds before #5414 stored
  /// (`"whisperKit"` included). Anything else is `nil`, so the caller uses its default.
  public init?(stored: String) {
    if let model = SpeechModelID(rawValue: stored) {
      self = model
    } else if ASRBackendType(rawValue: stored) == .whisper {
      self = .whisper
    } else {
      return nil
    }
  }

  /// The engine family that runs this model. Exhaustive, so a new model must name its family.
  public var family: ASRBackendType {
    switch self {
    case .parakeet: return .parakeet
    case .whisper: return .whisper
    case .cohereLarge, .cohereSmall: return .cohere
    }
  }

  /// The model's name in product text. Parakeet's version name comes from the serving model.
  public var displayName: String {
    switch self {
    case .parakeet, .whisper: return family.displayName
    case .cohereLarge: return "Cohere Large"
    case .cohereSmall: return "Cohere Small"
    }
  }

  /// The model a caller that names only a family gets. Cohere's is Small, the smaller download.
  public static func defaultModel(of family: ASRBackendType) -> SpeechModelID {
    switch family {
    case .parakeet: return .parakeet
    case .whisper: return .whisper
    case .cohere: return .cohereSmall
    }
  }

  /// Every engine family some model belongs to, once each, in model order. `ASRBackendType` is
  /// not `CaseIterable`; this list is derived from the models so it cannot miss a family that
  /// a model can select.
  public static var families: [ASRBackendType] {
    var seen: [ASRBackendType] = []
    for model in allCases where !seen.contains(model.family) {
      seen.append(model.family)
    }
    return seen
  }
}
