import EnviousWisprPipeline
import Testing

@testable import EnviousWisprAppKit

/// When this fails, the customer sees a file that did not run with no way on, or a button that
/// cannot work: Try again with no audio, Clean it again with no words.
@Suite("Transcribe a File problem pop-up", .tags(.productOutcome))
@MainActor
struct FileProblemTests {
  private typealias Refusal = FileImportCoordinator.FileImportRejection

  /// The refusal after this one. Exhaustive, so a new refusal does not compile until it has a
  /// place in the walk.
  private static func next(after refusal: Refusal) -> Refusal? {
    switch refusal {
    case .cannotRead: .noAudio
    case .noAudio: .noSpeechFound
    case .noSpeechFound: .engineNotInstalled
    case .engineNotInstalled: .engineNotReady
    case .engineNotReady: .engineRequiresExplicitRetry
    case .engineRequiresExplicitRetry: .polisherNotReady
    case .polisherNotReady: .failed("x")
    case .failed: .engineBusy(SharedEngineHolder.allCases[0])
    case .engineBusy(let holder):
      SharedEngineHolder.allCases.drop { $0 != holder }.dropFirst().first.map(Refusal.engineBusy)
    }
  }

  private static var refusals: [Refusal] {
    Array(sequence(first: Refusal.cannotRead, next: next(after:)))
  }

  private func problem(_ refusal: Refusal, audio: Bool, words: Bool) -> FileProblem {
    FileProblem(
      rejection: refusal, hasAudio: audio, hasWords: words, modelName: "Model-X",
      downloadSize: "size-x", fileName: "a.m4a", fileLength: "length-x")
  }

  @Test("every refusal offers only ways on that the app can carry out")
  func everyRefusal() {
    for refusal in Self.refusals {
      for audio in [true, false] {
        for words in [true, false] {
          let made = problem(refusal, audio: audio, words: words)
          let actions = [made.primary, made.secondary].compactMap { $0 }
          let label: Comment = "\(refusal) audio=\(audio) words=\(words): \(actions)"
          #expect(made.title.isEmpty == false && made.sentence.isEmpty == false, label)
          #expect(made.primary != made.secondary, label)
          #expect(made.offersPlay == (refusal == .noSpeechFound && audio && !words), label)
          if !audio {
            #expect(!actions.contains(.tryAgain) && !actions.contains(.tryAnotherModel), label)
          }
          if !words {
            #expect(!actions.contains(.cleanAgain) && !actions.contains(.readNow), label)
          } else {
            #expect(actions != [.chooseAnotherFile], label)
          }
        }
      }
    }
  }

  @Test("each refusal with the file in hand gets its own buttons")
  func buttonsWithoutWords() {
    for refusal in Self.refusals {
      let expected: [FileProblem.Action?] =
        switch refusal {
        case .cannotRead, .noAudio: [.chooseAnotherFile, nil]
        case .noSpeechFound: [.chooseAnotherFile, .tryAnotherModel]
        case .engineBusy(.abandonedDecode): [.quitApp, nil]
        case .engineBusy, .polisherNotReady, .failed: [.tryAgain, nil]
        case .engineNotInstalled: [.downloadModel, .changeModel]
        case .engineNotReady, .engineRequiresExplicitRetry: [.tryAgain, .changeModel]
        }
      let made = problem(refusal, audio: true, words: false)
      #expect([made.primary, made.secondary] == expected, "\(refusal)")
    }
  }

  @Test("with words in hand the cleanup runs again")
  func buttonsWithWords() {
    for refusal in Self.refusals {
      let made = problem(refusal, audio: false, words: true)
      let second: FileProblem.Action? = refusal == .polisherNotReady ? .readNow : nil
      #expect(made.primary == .cleanAgain && made.secondary == second, "\(refusal)")
    }
  }

  @Test("no speech in a file still in hand shows its length")
  func noSpeechShowsLength() {
    let made = problem(.noSpeechFound, audio: true, words: false)
    #expect(made.fileDetail?.contains("length-x") == true)
  }

  @Test("a missing model is named, with the size of its download")
  func missingModel() {
    let made = problem(.engineNotInstalled, audio: true, words: false)
    #expect(made.title.contains("Model-X"))
    #expect(made.sentence.contains("size-x"))
  }
}
