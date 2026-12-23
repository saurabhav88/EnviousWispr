import Testing

@testable import EnviousWisprAppKit

/// #5613: the one filled button on Set up.
///
/// **When this fails, a person is stuck on Set up:** the button starts a file with an engine that
/// is not on this Mac, stays grey with no way on, or transcribes again when only the cleanup
/// was asked for.
@Suite("Set up's main button", .tags(.productOutcome))
struct FileImportSetupActionTests {
  private static let blocks: [FileImportPolishBlock] = [
    .needsSetup, .downloading, .couldNotCheckKey, .availabilityUnconfirmed, .unsavedKey,
  ]

  private static func next(
    words: Bool = false, speech: Bool = true, polish: FileImportPolishReadiness = .ready,
    refused: Bool = false
  ) -> FileImportSetupAction {
    .next(hasWords: words, speechIsUsable: speech, polish: polish, wasRefused: refused)
  }

  @Test("a missing piece turns the button into the way to that piece")
  func missingPieces() {
    #expect(Self.next(speech: false) == .chooseSpeechModel)
    #expect(Self.next(speech: false).opens == .speechModel)
    for block in Self.blocks {
      let action = Self.next(polish: .blocked(block))
      #expect(action == .finishPolishSetup && action.opens == .polish, "\(block)")
      #expect(
        Self.next(speech: false, polish: .blocked(block)) == .chooseSpeechModel,
        "nothing runs without a speech model, so it comes first")
      #expect(
        Self.next(words: true, polish: .blocked(block)) == .finishPolishSetup, "\(block)")
    }
  }

  @Test("only the short check disables the button")
  func onlyCheckingDisables() {
    let actions: [FileImportSetupAction] = [
      .chooseSpeechModel, .finishPolishSetup, .checkingPolish, .cleanAgain, .tryAgain, .start,
    ]
    #expect(Self.next(polish: .blocked(.checking)) == .checkingPolish)
    #expect(actions.filter { !$0.isEnabled } == [.checkingPolish])
  }

  @Test("words in hand clean again and need no speech model; a refusal tries again")
  func runs() {
    #expect(Self.next() == .start)
    #expect(Self.next(refused: true) == .tryAgain)
    #expect(Self.next(words: true, speech: false) == .cleanAgain)
    #expect(Self.next(words: true, refused: true) == .cleanAgain)
    for action in [Self.next(), Self.next(refused: true), Self.next(words: true)] {
      #expect(action.opens == nil && action.showsArrow)
    }
  }
}
