/// #5414 §3.1: the speech model a user picks, as opposed to the engine family that runs it.
///
/// The ID is what is chosen and compared; `family` answers how that engine behaves (which
/// driver records it, which manager owns it). `parakeet` means whichever Parakeet model the
/// upgrade owner serves. Not stored in settings yet: `selectedBackend` still stores the family.
public enum SpeechModelID: String, CaseIterable, Sendable {
  case parakeet
  case whisper

  /// The engine family that runs this model. Exhaustive, so a new model must name its family.
  public var family: ASRBackendType {
    switch self {
    case .parakeet: return .parakeet
    case .whisper: return .whisper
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
