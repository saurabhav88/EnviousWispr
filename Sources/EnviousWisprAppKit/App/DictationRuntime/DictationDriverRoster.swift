import EnviousWisprCore
import EnviousWisprPipeline

/// #5414 §3.2: the one holder of every dictation driver, keyed by engine family.
///
/// Callers ask it for the driver of a family, whether any driver has a session active, and
/// walk `all` to fan a setting, a callback, a timer or a word list out to every driver. It
/// holds no state of its own and makes no policy choice: which family is selected, warmed or
/// parked stays with its existing owner.
///
/// A class so closures can capture it weakly, exactly as they captured each driver before.
@MainActor
final class DictationDriverRoster {
  private let parakeet: KernelDictationDriver
  private let whisper: KernelDictationDriver
  /// #5414: one driver serves both Cohere sizes. Nil when the caller builds none (tests); its
  /// family is then absent from `families`, so nothing can select it.
  private let cohere: KernelDictationDriver?

  /// Every family, in the order `SpeechModelID` lists them (Parakeet, Whisper, Cohere).
  let families: [ASRBackendType]
  /// Every driver, in `families` order. Fan-out loops walk this so each family is reached
  /// in the same order the hand-written pairs used.
  let all: [KernelDictationDriver]

  init(
    parakeet: KernelDictationDriver, whisper: KernelDictationDriver,
    cohere: KernelDictationDriver? = nil
  ) {
    self.parakeet = parakeet
    self.whisper = whisper
    self.cohere = cohere
    let families = SpeechModelID.families.filter { $0 != .cohere || cohere != nil }
    self.families = families
    var drivers: [KernelDictationDriver] = []
    for family in families {
      switch family {
      case .parakeet: drivers.append(parakeet)
      case .whisper: drivers.append(whisper)
      case .cohere: if let cohere { drivers.append(cohere) }
      }
    }
    self.all = drivers
  }

  /// The driver that records `family`. Exhaustive: a new family must name its driver here.
  func driver(for family: ASRBackendType) -> KernelDictationDriver {
    switch family {
    case .parakeet: return parakeet
    case .whisper: return whisper
    case .cohere:
      guard let cohere else {
        preconditionFailure("Cohere was selected where no Cohere driver exists (#5414)")
      }
      return cohere
    }
  }

  /// True while any driver's state `isActive` (loading the model, recording, transcribing
  /// or polishing).
  var isAnySessionActive: Bool {
    all.contains { $0.state.isActive }
  }
}
