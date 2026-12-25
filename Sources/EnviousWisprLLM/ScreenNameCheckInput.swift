import EnviousWisprCore
import Foundation

/// The word pieces a small model reads with.
struct SmallModelPieces: Sendable {
  let start: Int
  let separator: Int
  let padding: Int
  /// The marks around the heard words: ` <<` and `>> `.
  let opening: [Int]
  let closing: [Int]
  /// One text as pieces, without special pieces. White space makes no piece.
  let encode: @Sendable (String) -> [Int]

  init(start: Int, separator: Int, padding: Int, encode: @escaping @Sendable (String) -> [Int]) {
    self.start = start
    self.separator = separator
    self.padding = padding
    self.encode = encode
    opening = encode(" <<")
    closing = encode(">> ")
  }
}

/// The pieces of the small name model. They are the output classifier's: both models have the
/// same vocabulary, so the app ships one tokenizer.
typealias ScreenNamePieces = SmallModelPieces

extension ScreenNamePieces {
  init(contract: TokenizerContract, encode: @escaping @Sendable (String) -> [Int]) throws {
    guard let start = contract.specialTokenIds["cls"],
      let separator = contract.specialTokenIds["sep"],
      let padding = contract.specialTokenIds["pad"]
    else { throw OutputClassifierError.disabled(.unsupportedFamily) }
    // The trial's tokenizer drops accents and invisible marks of every script. The app's keeps
    // some of them, and a name with one would become an unknown word.
    self.init(start: start, separator: separator, padding: padding) { text in
      let kept = text.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
        let category = $0.properties.generalCategory
        return category != .nonspacingMark && category != .format
      }
      return encode(String(String.UnicodeScalarView(kept)))
    }
  }
}

/// One question as a small model reads it. The models learned on questions written exactly
/// this way, so a change here changes their answers.
///
/// The pieces: `[start] left << heard >> right [sep] shown [sep] tail`.
struct SmallModelInput: Equatable, Sendable {
  /// The pieces, without padding. Never more than the model's length.
  let ids: [Int]
  /// Where the heard words are in `ids`.
  let place: Range<Int>
  /// Where the shown words are in `ids`.
  let name: Range<Int>
  /// The model's facts about the question.
  let num: [Double]

  /// `nil` when the question does not fit, also without the rest of its sentence.
  init?(
    left: [Int], heard: [Int], right: [Int], shown: [Int], tail: [Int], num: [Double],
    length: Int, pieces: SmallModelPieces
  ) {
    var left = left
    var right = right
    // A long sentence loses its outer ends. Both sides get half of the room, and a short side
    // leaves its rest to the other one.
    let room =
      length
      - (3 + pieces.opening.count + heard.count + pieces.closing.count + shown.count
        + tail.count)
    guard room >= 0 else { return nil }
    if left.count + right.count > room {
      let kept = min(left.count, max(room / 2, room - right.count))
      left = Array(left.suffix(kept))
      right = Array(right.prefix(room - kept))
    }

    var ids = [pieces.start] + left + pieces.opening
    place = ids.count..<(ids.count + heard.count)
    ids += heard + pieces.closing + right + [pieces.separator]
    name = ids.count..<(ids.count + shown.count)
    ids += shown + [pieces.separator] + tail
    self.ids = ids
    self.num = num
  }
}

/// One question as the small name model reads it. `ScreenNameCheckTests` holds answers of the
/// trial copy. The tail is `heard sounds [sep] name sounds [sep]`.
struct ScreenNameCheckInput: Equatable, Sendable {
  static let length = 96

  let input: SmallModelInput

  var ids: [Int] { input.ids }
  var place: Range<Int> { input.place }
  var name: Range<Int> { input.name }

  init?(
    _ question: LearnedWordCheckQuestion,
    sound: (likeness: Double, heard: String, shown: String, sameConsonants: Bool),
    pieces: ScreenNamePieces
  ) {
    let context = question.contextRange
    let heardText = String(question.sentence[question.range])
    let tail =
      pieces.encode(Self.spaced(sound.heard)) + [pieces.separator]
      + pieces.encode(Self.spaced(sound.shown)) + [pieces.separator]
    guard
      let input = SmallModelInput(
        left: pieces.encode(
          String(question.sentence[context.lowerBound..<question.range.lowerBound])),
        heard: pieces.encode(heardText),
        right: pieces.encode(
          String(question.sentence[question.range.upperBound..<context.upperBound])),
        shown: pieces.encode(question.word), tail: tail,
        num: Self.numbers(
          heard: heardText, shown: question.word, likeness: sound.likeness,
          sameConsonants: sound.sameConsonants),
        length: Self.length, pieces: pieces)
    else { return nil }
    self.input = input
  }

  /// One sign after another, with spaces between.
  private static func spaced(_ signs: String) -> String {
    signs.unicodeScalars.map(String.init).joined(separator: " ")
  }

  // MARK: - The eight numbers

  /// Sound likeness, same consonants, letter likeness, same first letter, both lengths (at most
  /// 20, divided by 20), the heard words hold a space, they start with a capital.
  static func numbers(
    heard: String, shown: String, likeness: Double, sameConsonants: Bool
  ) -> [Double] {
    let a = letters(heard)
    let b = letters(shown)
    return [
      likeness,
      sameConsonants ? 1 : 0,
      (letterLikeness(a, b) * 1000).rounded(.toNearestOrEven) / 1000,
      a.first == b.first ? 1 : 0,
      Double(min(a.count, 20)) / 20,
      Double(min(b.count, 20)) / 20,
      heard.unicodeScalars.contains(" ") ? 1 : 0,
      heard.unicodeScalars.first?.properties.isUppercase == true ? 1 : 0,
    ]
  }

  /// The lower case letters and digits, as Python's `isalnum` sees them.
  private static func letters(_ text: String) -> [Unicode.Scalar] {
    text.lowercased().unicodeScalars.filter { scalar in
      switch scalar.properties.generalCategory {
      case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
        true
      default:
        scalar.properties.numericType != nil
      }
    }
  }

  /// Python's `difflib.SequenceMatcher(None, heard, shown).ratio()`. Not an edit distance.
  private static func letterLikeness(_ heard: [Unicode.Scalar], _ shown: [Unicode.Scalar])
    -> Double
  {
    let total = heard.count + shown.count
    return total == 0 ? 1 : Double(2 * matched(heard[...], shown[...])) / Double(total)
  }

  /// The longest common block (the leftmost of equals), then the same left and right of it.
  private static func matched(
    _ a: ArraySlice<Unicode.Scalar>, _ b: ArraySlice<Unicode.Scalar>
  ) -> Int {
    var best = (length: 0, a: a.startIndex, b: b.startIndex)
    // The length of the common block that ends at this letter of `b` and the last letter of `a`.
    var ending = [Int](repeating: 0, count: b.count)
    for i in a.indices {
      var diagonal = 0
      for (column, j) in b.indices.enumerated() {
        let above = ending[column]
        ending[column] = a[i] == b[j] ? diagonal + 1 : 0
        diagonal = above
        if ending[column] > best.length {
          best = (ending[column], i - ending[column] + 1, j - ending[column] + 1)
        }
      }
    }
    guard best.length > 0 else { return 0 }
    return best.length + matched(a[..<best.a], b[..<best.b])
      + matched(a[(best.a + best.length)...], b[(best.b + best.length)...])
  }
}
