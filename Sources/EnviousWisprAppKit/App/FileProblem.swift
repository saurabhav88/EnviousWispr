import EnviousWisprCore
import EnviousWisprPipeline

/// Why a file could not run, as the pop-up says it (#5613): a title, one sentence and the way
/// on. A pure value built from the refusal and from what the app still has in hand.
struct FileProblem: Equatable, Sendable {
  /// A way on. The page decides what each one does.
  enum Action: Equatable, Sendable {
    case chooseAnotherFile
    case tryAgain
    case tryAnotherModel
    case changeModel
    case downloadModel
    case cleanAgain
    case readNow
    case quitApp
  }

  /// The colour of the icon. Accent is for a problem with an easy answer and nothing wrong:
  /// a model to download, or words that are already safe.
  enum Tone: Equatable, Sendable {
    case warning
    case accent
  }

  let title: String
  let sentence: String
  /// The filled button, and what Return does.
  let primary: Action
  let secondary: Action?
  let symbol: String
  let tone: Tone
  /// Nil when there is no file to name.
  let fileName: String?
  /// The line under the file's name: how long it is and that it is still chosen.
  let fileDetail: String?
  /// The sentence asks the person to play the file, so the pop-up needs its Play button.
  let offersPlay: Bool

  /// - Parameters:
  ///   - hasAudio: the decoded audio is still in hand, so the file can run again as it is.
  ///   - hasWords: there is a transcript, so only the cleanup can run again.
  ///   - modelName: the speech model chosen for this file.
  ///   - downloadSize: that model's download size as the speech model list writes it.
  ///   - fileLength: the file's length as the page writes it; nil when it was never read.
  ///
  /// Main actor only for the list of file types, which the first page owns.
  @MainActor
  init(
    rejection: FileImportCoordinator.FileImportRejection, hasAudio: Bool, hasWords: Bool,
    modelName: String, downloadSize: String, fileName: String?, fileLength: String?
  ) {
    let base = Self.base(
      for: rejection, hasAudio: hasAudio, modelName: modelName, downloadSize: downloadSize)
    var title = base.title
    var sentence = base.sentence
    var primary = base.primary
    var secondary = base.secondary
    var symbol = base.symbol
    var tone = base.tone

    // With words in hand, choosing a file is no way on: the cleanup is what can run again.
    if hasWords {
      switch rejection {
      case .engineBusy(.abandonedDecode):
        // The engine is freed if the old transcription returns; if it never does, only
        // quitting frees it, so the sentence gives both.
        sentence = String(
          localized:
            "Your words are still here. Wait a moment, then clean it again. If that does not work, save what you need, then quit EnviousWispr and open it again.",
          comment:
            "Transcribe a File, problem pop-up: the last dictation never finished, and there is already a transcript."
        )
        primary = .cleanAgain
        secondary = nil
      case .engineBusy(.dictation), .engineBusy(.crashRecovery), .engineBusy(.fileImport),
        .engineBusy(.meeting):
        primary = .cleanAgain
        secondary = nil
      case .polisherNotReady:
        title = String(
          localized: "Your words are safe",
          comment: "Transcribe a File, problem pop-up: title when only the cleanup did not start.")
        sentence = String(
          localized:
            "The transcript is done, but the cleanup did not start. Read it now, or clean it again.",
          comment: "Transcribe a File, problem pop-up: only the cleanup did not start.")
        primary = .cleanAgain
        secondary = .readNow
        // Nothing is wrong with the words, so this one does not warn.
        symbol = "sparkles"
        tone = .accent
      case .cannotRead, .noAudio, .noSpeechFound, .engineNotInstalled, .engineNotReady,
        .engineRequiresExplicitRetry, .failed:
        sentence = String(
          localized: "Your words are still here. Clean it again when you are ready.",
          comment:
            "Transcribe a File, problem pop-up: something was refused and there is already a transcript."
        )
        primary = .cleanAgain
        secondary = nil
      }
    }

    self.title = title
    self.sentence = sentence
    self.primary = primary
    self.secondary = secondary
    self.symbol = symbol
    self.tone = tone
    self.fileName = fileName
    // Only here is the sound in hand and the question whether anyone talks in it.
    let asksToPlay = rejection == .noSpeechFound && hasAudio && !hasWords
    self.offersPlay = asksToPlay
    self.fileDetail =
      asksToPlay
      ? fileLength.map { length in
        String(
          localized: "\(length) · still selected",
          comment:
            "Transcribe a File, problem pop-up: under the file name. %@ is its length, such as 6 sec."
        )
      } : nil
  }

  private struct Base {
    let title: String
    let sentence: String
    let primary: Action
    var secondary: Action? = nil
    let symbol: String
    var tone: Tone = .warning
  }

  /// The problem when there are no words yet. Running again needs the audio; without it the
  /// way on is to choose a file.
  @MainActor
  private static func base(
    for rejection: FileImportCoordinator.FileImportRejection, hasAudio: Bool, modelName: String,
    downloadSize: String
  ) -> Base {
    let again: Action = hasAudio ? .tryAgain : .chooseAnotherFile
    switch rejection {
    case .cannotRead:
      let formats = TranscribeFileView.supportedFormats.joined(separator: ", ")
      return Base(
        title: String(
          localized: "We cannot open this file",
          comment: "Transcribe a File, problem pop-up: title when the file cannot be read."),
        sentence: String(
          localized: "It may be damaged. These types work: \(formats).",
          comment:
            "Transcribe a File, problem pop-up: the file cannot be read. %@ is a list of file types, such as m4a, mp3."
        ),
        primary: .chooseAnotherFile, symbol: "doc")
    case .noAudio:
      return Base(
        title: String(
          localized: "This file has no sound",
          comment: "Transcribe a File, problem pop-up: title when the file has no audio."),
        sentence: String(
          localized:
            "There is nothing to write down. If it is a video, check that it was recorded with sound.",
          comment: "Transcribe a File, problem pop-up: the file has no audio."),
        primary: .chooseAnotherFile, symbol: "mic.slash")
    case .noSpeechFound:
      return Base(
        title: String(
          localized: "No speech found",
          comment: "Transcribe a File, problem pop-up: title when no words were heard."),
        sentence: hasAudio
          ? String(
            localized:
              "We heard no words in this file. Play the file to check that someone talks in it.",
            comment: "Transcribe a File, problem pop-up: no words were heard in the file.")
          : TranscribeFileView.sentence(for: rejection),
        primary: .chooseAnotherFile, secondary: hasAudio ? .tryAnotherModel : nil,
        symbol: "exclamationmark.triangle")
    case .engineBusy(.dictation):
      return Base(
        title: String(
          localized: "A dictation is running",
          comment: "Transcribe a File, problem pop-up: title when a dictation is in the way."),
        sentence: hasAudio
          ? String(
            localized: "Finish your dictation first. Your file and your choices stay here.",
            comment: "Transcribe a File, problem pop-up: a dictation is in the way.")
          : String(
            localized: "Finish your dictation first. Nothing here is lost.",
            comment: "Transcribe a File, problem pop-up: a dictation is in the way."),
        primary: again, symbol: "mic")
    case .engineBusy(.crashRecovery):
      return Base(
        title: String(
          localized: "Finishing an earlier dictation",
          comment:
            "Transcribe a File, problem pop-up: title while an interrupted dictation is recovered."),
        sentence: String(
          localized: "Wait a moment. Nothing here is lost.",
          comment:
            "Transcribe a File, problem pop-up: an interrupted dictation is being recovered."),
        primary: again, symbol: "arrow.clockwise")
    case .engineBusy(.fileImport):
      return Base(
        title: String(
          localized: "Another file is being transcribed",
          comment: "Transcribe a File, problem pop-up: title when another file is running."),
        sentence: String(
          localized: "Wait until it finishes. Nothing here is lost.",
          comment:
            "Transcribe a File, problem pop-up: another file or a meeting is being transcribed."),
        primary: again, symbol: "doc")
    case .engineBusy(.meeting):
      return Base(
        title: String(
          localized: "A meeting is being transcribed",
          comment: "Transcribe a File, problem pop-up: title when a meeting is in the way."),
        sentence: String(
          localized: "Wait until it finishes. Nothing here is lost.",
          comment:
            "Transcribe a File, problem pop-up: another file or a meeting is being transcribed."),
        primary: again, symbol: "person.2")
    case .engineBusy(.abandonedDecode):
      // Quitting drops the audio in hand, so the sentence says to choose the file again.
      return Base(
        title: String(
          localized: "The last dictation is still running",
          comment:
            "Transcribe a File, problem pop-up: title when a dictation never finished transcribing."
        ),
        sentence: String(
          localized:
            "Quit EnviousWispr and open it again. Then choose this file again.",
          comment:
            "Transcribe a File, problem pop-up: only restarting the app frees the speech model."),
        primary: .quitApp, symbol: "mic")
    case .engineNotInstalled:
      return Base(
        title: String(
          localized: "\(modelName) is not on this Mac",
          comment:
            "Transcribe a File, problem pop-up: title when the speech model is not downloaded. %@ is its name."
        ),
        sentence: String(
          localized:
            "It is a \(downloadSize) download. You can also use a model that you already have.",
          comment:
            "Transcribe a File, problem pop-up: the speech model is not downloaded. %@ is its download size, such as 1.4 GB."
        ),
        primary: .downloadModel, secondary: .changeModel, symbol: "square.and.arrow.down",
        tone: .accent)
    case .engineNotReady:
      return Base(
        title: notStartedTitle,
        sentence: hasAudio
          ? String(
            localized: "Your file is fine and it is still here. Nothing is lost.",
            comment: "Transcribe a File, problem pop-up: the speech model did not start.")
          : chooseAgainSentence,
        primary: again, secondary: .changeModel, symbol: "arrow.clockwise")
    case .engineRequiresExplicitRetry:
      // Today's sentence: it says where the Try Again that allows another load is.
      return Base(
        title: notStartedTitle,
        sentence: TranscribeFileView.sentence(for: rejection),
        primary: again, secondary: .changeModel, symbol: "arrow.clockwise")
    case .polisherNotReady, .failed:
      // The cleanup refusal is only met with words, which the caller words itself; without
      // them it is an unfinished file.
      return unfinished(hasAudio: hasAudio)
    }
  }

  private static var notStartedTitle: String {
    String(
      localized: "The speech model did not start",
      comment: "Transcribe a File, problem pop-up: title when the speech model did not start.")
  }

  /// Today's sentence for an unfinished file, true only while the audio is gone.
  private static var chooseAgainSentence: String {
    String(
      localized: "The import didn't finish. Select the file again to retry.",
      comment: "Transcribe a File: why the file was refused.")
  }

  private static func unfinished(hasAudio: Bool) -> Base {
    Base(
      title: String(
        localized: "The file did not finish",
        comment: "Transcribe a File, problem pop-up: title when the run failed."),
      sentence: hasAudio
        ? String(
          localized: "Your file is still here, so you do not need to choose it again.",
          comment: "Transcribe a File, problem pop-up: the run failed and can start again.")
        : chooseAgainSentence,
      primary: hasAudio ? .tryAgain : .chooseAnotherFile, symbol: "exclamationmark.triangle")
  }
}

extension FileProblem.Action {
  /// What its button says.
  var title: String {
    switch self {
    case .chooseAnotherFile:
      String(
        localized: "Choose another file",
        comment: "Transcribe a File, Choose a file step: button under the file being read.")
    case .tryAgain:
      String(
        localized: "Try again",
        comment:
          "Transcribe a File, Set up: button that starts the same file again after a refusal."
      )
    case .tryAnotherModel:
      String(
        localized: "Try another model",
        comment: "Transcribe a File, problem pop-up: button that opens the speech model list.")
    case .changeModel:
      String(
        localized: "Change model",
        comment: "Transcribe a File, problem pop-up: button that opens the speech model list.")
    case .downloadModel:
      String(
        localized: "Download",
        comment: "Transcribe a File, problem pop-up: button that downloads the speech model.")
    case .cleanAgain:
      String(
        localized: "Clean it again",
        comment: "Transcribe a File, Set up: button that runs only the cleanup again.")
    case .readNow:
      String(
        localized: "Read it now",
        comment: "Transcribe a File, problem pop-up: button that closes it to show the transcript.")
    case .quitApp:
      String(
        localized: "Quit EnviousWispr…",
        comment: "Transcribe a File, problem pop-up: button that quits the app.")
    }
  }
}
