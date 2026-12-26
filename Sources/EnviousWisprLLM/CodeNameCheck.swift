import ArgmaxOSS
import EnviousWisprCore
import Foundation

/// Answers "was this code name on screen meant here?" (#5556), with a small model that ships in
/// the app. It loads in the background, stays in memory, and answers one question at a time.
///
/// Every failure throws. The caller then keeps the text it has, so a missing or broken model
/// never stops a dictation. The sentence, the name and the window line never reach a log or an
/// error.
package final class CodeNameCheck: LearnedWordChecking {
  package let armName = "code-name-check"
  /// One model and one scale, so two scores can be compared.
  package let scoresAreComparable = true

  private let model: BackgroundModel<SmallModel>

  /// `resourceURL` is normally `Bundle.main.resourceURL`.
  package convenience init(resourceURL: URL?) {
    self.init(load: {
      guard let resourceURL else { throw OutputClassifierError.disabled(.missingFile) }
      return try await Self.load(resourceURL: resourceURL)
    })
  }

  init(load: @escaping @Sendable () async throws -> SmallModel) {
    model = BackgroundModel(name: "CodeNameCheck", load: load)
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

  /// The model's own word pieces. It has no contract file, so the special pieces are here.
  static func pieces(resourceURL: URL) async throws -> SmallModelPieces {
    let folder = resourceURL.appendingPathComponent("CodeNameCheckWords", isDirectory: true)
    for file in ["tokenizer.json", "tokenizer_config.json", "config.json"]
    where !FileManager.default.fileExists(atPath: folder.appendingPathComponent(file).path) {
      throw OutputClassifierError.disabled(.missingFile)
    }
    let tokenizer: TokenizerWrapper
    do {
      tokenizer = try await AutoTokenizerWrapper.from(modelFolder: folder, strict: true)
    } catch {
      throw OutputClassifierError.disabled(.tokenizerLoadFailed)
    }
    return SmallModelPieces(start: 1, separator: 2, padding: 0) { text in
      // The trial reads nothing here; this tokenizer makes one piece.
      text.allSatisfy(\.isWhitespace) ? [] : tokenizer.encode(text: text, addSpecialTokens: false)
    }
  }

  /// Load, and ask the model one known question.
  private static func load(resourceURL: URL) async throws -> SmallModel {
    let model = try await SmallModel.load(
      name: "CodeNameCheck", resourceURL: resourceURL,
      pieces: try await pieces(resourceURL: resourceURL),
      length: CodeNameCheckInput.length, numbers: CodeNameCheckInput.numbers)
    try await selfTest(model)
    return model
  }

  /// A made-up question. The trial copy answers 0.994; a broken model or no number is far off.
  ///
  /// Keep it: a first copy of this model gave wrong answers without any error on an M1 with macOS 26.6,
  /// and right ones on an M6. The step was "gather along an axis" in 16 bit; the model has none now.
  private static func selfTest(_ model: SmallModel) async throws {
    let sentence = "Set the max retree count to five."
    let heard = sentence.index(sentence.startIndex, offsetBy: 8)
    let code = CodeNameFacts(
      words: "max retry count", line: "  let maxRetryCount = 3",
      note: "camel | m a k s r e t r E t s U n t | m a k s r e t r i t s U n t",
      numbers: [0.901, 0, 0, 0, 0, 0.75, 0, 0, 0, 0.857, 1, 1, 0.978, 1])
    let question = LearnedWordCheckQuestion(
      id: 0, sentence: sentence, range: heard..<sentence.index(heard, offsetBy: 16),
      contextRange: sentence.startIndex..<sentence.endIndex, word: "maxRetryCount", code: code)
    let score = try? await model.score {
      CodeNameCheckInput.read(question, code: code, pieces: $0)
    }
    guard let score, abs(score - 0.994) < 0.1 else {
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
      guard let code = question.code else { throw SmallModelFailure.unavailable(.inferenceError) }
      let score = try await model.score {
        CodeNameCheckInput.read(question, code: code, pieces: $0)
      }
      decisions.append(
        LearnedWordCheckDecision(questionID: question.id, approved: score >= 0.87, score: score))
    }
    return decisions
  }
}
