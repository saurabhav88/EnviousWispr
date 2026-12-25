import EnviousWisprCore
import Foundation

/// One question as the small code name model reads it. `CodeNameCheckTests` holds answers of the
/// trial copy. The shown words are the name as words, the tail is `window line [sep] note [sep]`,
/// and the white space next to the heard words is left out.
enum CodeNameCheckInput {
  static let length = 128
  static let numbers = 14

  /// `nil` when the question does not fit, also without the rest of its sentence.
  static func read(
    _ question: LearnedWordCheckQuestion, code: CodeNameFacts, pieces: SmallModelPieces
  ) -> SmallModelInput? {
    let context = question.contextRange
    let before = question.sentence[context.lowerBound..<question.range.lowerBound]
    let after = question.sentence[question.range.upperBound..<context.upperBound]
    let tail =
      pieces.encode(code.line) + [pieces.separator] + pieces.encode(code.note)
      + [pieces.separator]
    return SmallModelInput(
      left: pieces.encode(String(before.reversed().drop(while: \.isWhitespace).reversed())),
      heard: pieces.encode(String(question.sentence[question.range])),
      right: pieces.encode(String(after.drop(while: \.isWhitespace))),
      shown: pieces.encode(code.words), tail: tail, num: code.numbers, length: length,
      pieces: pieces)
  }
}
