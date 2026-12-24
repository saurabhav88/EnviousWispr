import EnviousWisprCore
import Foundation

/// The word pieces the small name model reads with. They are the output classifier's: both
/// models have the same vocabulary, so the app ships one tokenizer.
struct ScreenNamePieces: Sendable {
  let start: Int
  let separator: Int
  let padding: Int
  /// The marks around the heard words: ` <<` and `>> `.
  let opening: [Int]
  let closing: [Int]
  /// One text as pieces, without special pieces. White space makes no piece.
  let encode: @Sendable (String) -> [Int]

  init(contract: TokenizerContract, encode: @escaping @Sendable (String) -> [Int]) throws {
    guard let start = contract.specialTokenIds["cls"],
      let separator = contract.specialTokenIds["sep"],
      let padding = contract.specialTokenIds["pad"]
    else { throw OutputClassifierError.disabled(.unsupportedFamily) }
    self.start = start
    self.separator = separator
    self.padding = padding
    // The trial's tokenizer drops accents and invisible marks of every script. The app's keeps
    // some of them, and a name with one would become an unknown word.
    self.encode = { text in
      let kept = text.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
        let category = $0.properties.generalCategory
        return category != .nonspacingMark && category != .format
      }
      return encode(String(String.UnicodeScalarView(kept)))
    }
    opening = encode(" <<")
    closing = encode(">> ")
  }
}

/// One question as the small name model reads it. The model learned on questions written exactly
/// this way, so a change here changes its answers. `ScreenNameCheckTests` holds answers of the
/// trial copy.
///
/// The pieces:
/// `[CLS] left << heard >> right [SEP] name [SEP] heard sounds [SEP] name sounds [SEP]`.
struct ScreenNameCheckInput: Equatable, Sendable {
  static let length = 96

  /// The pieces, without padding. Never more than `length`.
  let ids: [Int]
  /// Where the heard words are in `ids`.
  let place: Range<Int>
  /// Where the visible name is in `ids`.
  let name: Range<Int>
  /// Eight facts about the two words, see `numbers`.
  let num: [Double]

  /// `nil` when the question does not fit, also without the rest of its sentence.
  init?(
    _ question: LearnedWordCheckQuestion,
    sound: (likeness: Double, heard: String, shown: String, sameConsonants: Bool),
    pieces: ScreenNamePieces
  ) {
    let context = question.contextRange
    let heardText = String(question.sentence[question.range])
    var left = pieces.encode(
      String(question.sentence[context.lowerBound..<question.range.lowerBound]))
    var right = pieces.encode(
      String(question.sentence[question.range.upperBound..<context.upperBound]))
    let heard = pieces.encode(heardText)
    let shown = pieces.encode(question.word)
    let sounds =
      [pieces.separator] + pieces.encode(Self.spaced(sound.heard))
      + [pieces.separator] + pieces.encode(Self.spaced(sound.shown)) + [pieces.separator]

    // A long sentence loses its outer ends. Both sides get half of the room, and a short side
    // leaves its rest to the other one.
    let room =
      Self.length
      - (2 + pieces.opening.count + heard.count + pieces.closing.count + shown.count
        + sounds.count)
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
    ids += shown + sounds
    self.ids = ids
    num = Self.numbers(
      heard: heardText, shown: question.word, likeness: sound.likeness,
      sameConsonants: sound.sameConsonants)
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
