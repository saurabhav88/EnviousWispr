import EnviousWisprCore
import Foundation

/// One question as the dictionary model reads it (#5673): an exact copy of `Reader.read` in
/// `scripts/dictionary-judge/reference.py`, on Unicode scalars. The model learned on questions
/// written exactly this way, so a change here needs a new model. `DictionaryJudgeParityTests`
/// holds the reference answers.
///
/// The pieces: `<s> left << heard >> right </s> word </s> h_e_a_r_d </s> w_o_r_d </s>`.
struct DictionaryJudgeInput: Equatable, Sendable {
  static let length = 96
  /// Letter and sound clues, word table clues, word piece clues.
  static let numberCount = 18 + 5 + 6
  static let begin = 0
  static let padding = 1
  static let end = 2
  /// The marks around the heard words, ` <<` and `>> `, as the reference tokenizer gives them.
  /// Constants, because `UnigramTokenizer` gives no piece for the space at the end.
  static let opening = [4194, 13081]
  static let closing = [969, 2656, 6]
  /// Scalars of context that are read on each side, and pieces kept of each of the two words.
  private static let context = 600
  private static let wordPieces = 24

  /// The pieces, without padding. Never more than `length`.
  let ids: [Int]
  /// Where the heard words are in `ids`.
  let place: Range<Int>
  /// Where the dictionary word is in `ids`.
  let name: Range<Int>
  /// The 29 numbers, see `DictionaryClues`.
  let num: [Double]

  /// Only the text of `question.contextRange` is read.
  init(_ question: LearnedWordCheckQuestion, tokenizer: UnigramTokenizer, words: WordTable) {
    let text = question.sentence.unicodeScalars
    let before = Array(text[question.contextRange.lowerBound..<question.range.lowerBound])
    let after = Array(text[question.range.upperBound..<question.contextRange.upperBound])
    let heardText = Array(text[question.range])
    let word = Array(question.word.unicodeScalars)

    func pieces(_ scalars: some Sequence<Unicode.Scalar>) -> [Int] {
      var view = String.UnicodeScalarView()
      view.append(contentsOf: scalars)
      return tokenizer.encodePieces(String(view), keepsEndSpace: true)
    }
    /// `h e a r d`, with `_` for a space.
    func spelled(_ scalars: [Unicode.Scalar]) -> [Int] {
      var out: [Unicode.Scalar] = []
      for scalar in scalars.map({ $0 == " " ? "_" : $0 }).prefix(Self.wordPieces) {
        if !out.isEmpty { out.append(" ") }
        out.append(scalar)
      }
      return pieces(out)
    }

    let leftText = before.prefix(
      upTo: before.lastIndex { !PythonText.isSpace($0) }.map { $0 + 1 } ?? 0)
    let rightText = after.drop(while: PythonText.isSpace)
    var left = pieces(leftText.suffix(Self.context))
    var right = pieces(rightText.prefix(Self.context))
    let heard = Array(pieces(heardText).prefix(Self.wordPieces))
    let shown = Array(pieces(word).prefix(Self.wordPieces))
    var letters = spelled(heardText) + [Self.end] + spelled(word) + [Self.end]

    var room =
      Self.length - 3 - Self.opening.count - Self.closing.count - heard.count - shown.count
      - letters.count
    if room < 0 {
      letters = Array(letters.prefix(max(0, letters.count + room)))
      room = 0
    }
    // A long sentence loses its outer ends. Both sides get half of the room, and a short side
    // leaves its rest to the other one.
    if left.count + right.count > room {
      let kept = min(left.count, max(room / 2, room - right.count))
      left = Array(left.suffix(kept))
      right = Array(right.prefix(room - kept))
    }

    var ids = [Self.begin] + left + Self.opening
    place = ids.count..<(ids.count + heard.count)
    ids += heard + Self.closing + right + [Self.end]
    name = ids.count..<(ids.count + shown.count)
    ids += shown + [Self.end] + letters
    self.ids = Array(ids.prefix(Self.length))
    num =
      DictionaryClues.letterClues(before: before, heard: heardText, word: word)
      + DictionaryClues.wordClues(heard: heardText, word: word, table: words)
      + DictionaryClues.pieceClues(
        heard: pieces(PythonText.lower(heardText)), word: pieces(PythonText.lower(word)),
        score: tokenizer.score(of:))
  }
}
