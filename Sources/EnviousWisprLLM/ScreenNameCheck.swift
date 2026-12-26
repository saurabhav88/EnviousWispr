import CoreML
import EnviousWisprCore
import Foundation

/// Answers "was this visible name meant here?" for the names on screen (#5556), with a small
/// model that ships in the app. It loads in the background, stays in memory, and answers one
/// question at a time.
///
/// Every failure throws. The caller then keeps the text it has, so a missing or broken model
/// never stops a dictation. The sentence and the two words never reach a log or an error.
package final class ScreenNameCheck: LearnedWordChecking {
  /// How alike two words sound: `ScreenNameSound.compare` from PostProcessing. LLM does not
  /// depend on that module.
  package typealias Sound =
    @Sendable (_ heard: String, _ shown: String) -> (
      likeness: Double, heard: String, shown: String, sameConsonants: Bool
    )

  package let armName = "screen-name-check"
  /// One model and one scale, so two scores can be compared.
  package let scoresAreComparable = true

  private let model: BackgroundModel<SmallModel>
  private let sound: Sound

  /// `resourceURL` is normally `Bundle.main.resourceURL`.
  package convenience init(resourceURL: URL?, sound: @escaping Sound) {
    self.init(
      load: {
        guard let resourceURL else { throw OutputClassifierError.disabled(.missingFile) }
        return try await Self.load(resourceURL: resourceURL)
      }, sound: sound)
  }

  init(load: @escaping @Sendable () async throws -> SmallModel, sound: @escaping Sound) {
    model = BackgroundModel(name: "ScreenNameCheck", load: load)
    self.sound = sound
  }

  // MARK: - Loading

  /// Starts loading in the background, once. Returns at once. Call it as often as you like.
  package func prepare() {
    model.prepare()
  }

  /// Drops the loaded model or cancels an in-flight load. A failed load stays unavailable.
  @discardableResult
  package func release() -> Bool {
    model.release()
  }

  /// The load that runs now. Tests wait for its end; `decide` never does.
  var loading: Task<Void, Never>? {
    model.loading
  }

  /// Load, and ask the model one known question.
  private static func load(resourceURL: URL) async throws -> SmallModel {
    let (tokenizer, contract) = try await CoreMLOutputClassifier.loadTokenizer(
      resourceURL: resourceURL)
    let pieces = try SmallModelPieces(contract: contract) { text in
      tokenizer.encode(text: text, addSpecialTokens: false)
    }
    let model = try await SmallModel.load(
      name: "ScreenNameCheck", resourceURL: resourceURL, pieces: pieces,
      length: ScreenNameCheckInput.length, numbers: 8)
    try await selfTest(model)
    return model
  }

  /// A made-up question. The trial copy answers 0.892; a broken model or no number is far off.
  private static func selfTest(_ model: SmallModel) async throws {
    let sentence = "Hi Sersha, Xiomara and Hygien."
    let heard = sentence.index(sentence.startIndex, offsetBy: 3)
    let question = LearnedWordCheckQuestion(
      id: 0, sentence: sentence, range: heard..<sentence.index(heard, offsetBy: 6),
      contextRange: sentence.startIndex..<sentence.endIndex, word: "Saoirse")
    let score = try? await score(question, sound: (0.931, "serSa", "sErSa", true), by: model)
    guard let score, abs(score - 0.892) < 0.1 else {
      throw OutputClassifierError.disabled(.fixtureSelfTestFailed)
    }
  }

  // MARK: - Answers

  /// Throws at once when the model is not ready or did not load; never waits for a load.
  package func decide(_ questions: [LearnedWordCheckQuestion]) async throws
    -> [LearnedWordCheckDecision]
  {
    let model = try model.loaded
    var decisions: [LearnedWordCheckDecision] = []
    for question in questions {
      try Task.checkCancellation()
      let score = try await Self.score(
        question, sound: sound(String(question.sentence[question.range]), question.word),
        by: model)
      decisions.append(
        LearnedWordCheckDecision(questionID: question.id, approved: score >= 0.5, score: score))
    }
    return decisions
  }

  private static func score(
    _ question: LearnedWordCheckQuestion,
    sound: (likeness: Double, heard: String, shown: String, sameConsonants: Bool),
    by model: SmallModel
  ) async throws -> Double {
    try await model.score { ScreenNameCheckInput(question, sound: sound, pieces: $0)?.input }
  }
}
