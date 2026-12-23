import Foundation

/// The one filled button on Set up (#5613): what it says and what it does. It replaces a
/// disabled Continue, so a person who is not ready yet is taken to what is missing.
enum FileImportSetupAction: Equatable {
  case chooseSpeechModel
  case finishPolishSetup
  case checkingPolish
  case cleanAgain
  case tryAgain
  case start

  /// The first thing that applies. `speechIsUsable` is not asked once there are words: only the
  /// cleanup runs again then.
  static func next(
    hasWords: Bool, speechIsUsable: Bool, polish: FileImportPolishReadiness, wasRefused: Bool
  ) -> FileImportSetupAction {
    if !hasWords, !speechIsUsable { return .chooseSpeechModel }
    switch polish {
    case .blocked(.checking): return .checkingPolish
    // A download can take many minutes: the button opens the page that shows it.
    case .blocked(.needsSetup), .blocked(.downloading), .blocked(.couldNotCheckKey),
      .blocked(.availabilityUnconfirmed), .blocked(.unsavedKey):
      return .finishPolishSetup
    case .ready: break
    }
    if hasWords { return .cleanAgain }
    return wasRefused ? .tryAgain : .start
  }

  var isEnabled: Bool { self != .checkingPolish }

  /// The page the button opens, or nil when it runs the file.
  var opens: FileImportCoordinator.SetupPage? {
    switch self {
    case .chooseSpeechModel: .speechModel
    case .finishPolishSetup: .polish
    case .checkingPolish, .cleanAgain, .tryAgain, .start: nil
    }
  }

  /// Only the buttons that start work carry the forward arrow.
  var showsArrow: Bool {
    switch self {
    case .start, .tryAgain, .cleanAgain: true
    case .chooseSpeechModel, .finishPolishSetup, .checkingPolish: false
    }
  }

  var title: String {
    switch self {
    case .chooseSpeechModel:
      String(
        localized: "Choose a speech model",
        comment:
          "Transcribe a File, Set up: the main button when the chosen speech model is not on this Mac. Opens the model list."
      )
    case .finishPolishSetup:
      String(
        localized: "Finish AI polish setup",
        comment:
          "Transcribe a File, Set up: the main button when the chosen AI polish still needs a step. Opens the AI polish page."
      )
    case .checkingPolish:
      String(
        localized: "Checking AI polish",
        comment: "Transcribe a File, Set up: the main button, disabled, during a short check.")
    case .cleanAgain:
      String(
        localized: "Clean it again",
        comment: "Transcribe a File, Set up: button that runs only the cleanup again.")
    case .tryAgain:
      String(
        localized: "Try again",
        comment:
          "Transcribe a File, Set up: button that starts the same file again after a refusal."
      )
    case .start:
      String(
        localized: "Start transcription",
        comment: "Transcribe a File, Set up: button that starts the run.")
    }
  }
}

extension FileImportCoordinator {
  /// Does what the button says. Asked again at the press, because a disabled or relabelled
  /// button is a picture and this is the admission: a key can be cleared on the AI Polish page
  /// while Set up stays open (found by Codex on the old Review step).
  func perform(_ action: FileImportSetupAction) {
    if let page = action.opens {
      openSetupPage(page)
    } else if action.isEnabled {
      advance()
    }
  }
}
