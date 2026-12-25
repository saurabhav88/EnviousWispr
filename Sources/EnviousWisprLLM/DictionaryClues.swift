import Foundation

/// The parts of Python that the trial scripts read text with, on Unicode scalars. Swift's own
/// text functions work on characters or follow other rules, and a model that learned on one
/// reading gives other answers on another.
enum PythonText {
  typealias Scalars = [Unicode.Scalar]

  /// `str.isalnum` for one character.
  static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
      true
    default:
      scalar.properties.numericType != nil
    }
  }

  /// `str.isspace` for one character: what `split`, `strip` and `rstrip` cut at.
  static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
    scalar.properties.isWhitespace || (0x1C...0x1F).contains(scalar.value)
  }

  /// `str.split()`.
  static func words(_ text: Scalars) -> [ArraySlice<Unicode.Scalar>] {
    text.split(whereSeparator: isSpace)
  }

  /// `str.lower()`. Unlike `String.lowercased()`, a Greek capital sigma that ends a word becomes ς.
  static func lower(_ text: Scalars) -> Scalars {
    var out: Scalars = []
    out.reserveCapacity(text.count)
    for (index, scalar) in text.enumerated() {
      if scalar == "\u{03A3}" {
        out.append(isFinal(text, at: index) ? "\u{03C2}" : "\u{03C3}")
      } else {
        out += scalar.properties.lowercaseMapping.unicodeScalars
      }
    }
    return out
  }

  /// Unicode's Final_Sigma: a cased letter before, none after, both past case-ignorable signs.
  private static func isFinal(_ text: Scalars, at index: Int) -> Bool {
    func isCased(_ found: Unicode.Scalar?) -> Bool { found?.properties.isCased == true }
    let before = text[..<index].last { !$0.properties.isCaseIgnorable }
    let after = text[(index + 1)...].first { !$0.properties.isCaseIgnorable }
    return isCased(before) && !isCased(after)
  }

  /// `difflib.SequenceMatcher(None, a, b, autojunk=False).ratio()`, and 1 for two empty texts.
  /// Not an edit distance.
  static func ratio(_ a: Scalars, _ b: Scalars) -> Double {
    let total = a.count + b.count
    return total == 0 ? 1 : Double(2 * matched(a[...], b[...])) / Double(total)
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

  /// `round(value, digits)`: the exact binary value, and half to even on a true tie. C's `printf`
  /// rounds the same way; scaling by a power of ten first does not.
  static func round(_ value: Double, digits: Int) -> Double {
    Double(String(format: "%.*f", Int32(digits), value)) ?? value
  }
}

/// The 29 numbers of the dictionary model (#5673): an exact copy of `letter_clues`, `word_clues`
/// and `piece_clues` in `scripts/dictionary-judge/reference.py`, which the model learned on.
enum DictionaryClues {
  typealias Scalars = PythonText.Scalars

  // MARK: - How a text is spelled and sounds

  private static func table(_ from: String, _ to: [String]) -> [Unicode.Scalar: Scalars] {
    Dictionary(uniqueKeysWithValues: zip(from.unicodeScalars, to.map { Array($0.unicodeScalars) }))
  }

  private static func table(_ from: String, _ to: String) -> [Unicode.Scalar: Scalars] {
    table(from, to.unicodeScalars.map { String($0) })
  }

  private static let cyrillic = table(
    "абвгдеёзийклмнопрстуфхыэ", "abvgdeoziiklmnoprstufhie"
  ).merging(
    table(
      "жцчшщъьюяіїєґ",
      ["Z", "ts", "C", "S", "S", "", "", "iu", "ia", "i", "i", "e", "g"]),
    uniquingKeysWith: { _, new in new })
  private static let greek = table("αβγδεζηθικλμνξοπρσςτυφχω", "avgdeziTiklmnxoprsstifho")
  private static let folded = table(
    "ßłøæœđðþı", ["ss", "l", "o", "e", "e", "d", "d", "t", "i"])

  private static func pairs(_ list: [(String, String)]) -> [(from: Scalars, to: Scalars)] {
    list.map { (Array($0.0.unicodeScalars), Array($0.1.unicodeScalars)) }
  }

  private static let starts = pairs([("kn", "n"), ("wr", "r"), ("ps", "s"), ("pt", "t")])
  private static let groups = pairs([
    ("tsch", "C"), ("sch", "S"), ("tch", "C"), ("eau", "o"), ("ough", "o"), ("igh", "ai"),
    ("sh", "S"), ("ch", "C"), ("cz", "C"), ("sz", "S"), ("rz", "Z"), ("ph", "f"), ("th", "t"),
    ("gh", "g"), ("ck", "k"), ("cq", "k"), ("qu", "kv"), ("wh", "v"), ("dg", "j"), ("gn", "n"),
    ("nj", "n"), ("lj", "l"), ("oo", "u"), ("ou", "u"), ("ee", "i"), ("ea", "i"), ("ie", "i"),
    ("ei", "ai"), ("ey", "ai"), ("ay", "ai"), ("eu", "oi"), ("aw", "o"), ("au", "o"),
    ("ow", "o"),
  ])
  private static let singles = pairs([
    ("c", "k"), ("q", "k"), ("x", "ks"), ("w", "v"), ("y", "i"), ("h", ""),
  ])
  private static let coarse = table("bdgvzSZCjx", "ptkfssssss")
  private static let vowels = Set("aeiou".unicodeScalars)

  /// Lower case letters and digits without accents. Cyrillic and Greek become Latin letters.
  static func plain(_ text: Scalars) -> Scalars {
    let composed = String(String.UnicodeScalarView(text)).precomposedStringWithCanonicalMapping
    let lower = PythonText.lower(Array(composed.unicodeScalars))
      .map { $0 == "й" ? Unicode.Scalar("и") : $0 }
    let decomposed = String(String.UnicodeScalarView(lower)).decomposedStringWithCompatibilityMapping
    var out: Scalars = []
    for scalar in decomposed.unicodeScalars {
      let category = scalar.properties.generalCategory
      if category == .nonspacingMark || category == .format { continue }
      guard PythonText.isAlphanumeric(scalar) else {
        out.append(" ")
        continue
      }
      out += cyrillic[scalar] ?? greek[scalar] ?? folded[scalar] ?? [scalar]
    }
    return out
  }

  private static func withoutDoubles(_ text: Scalars) -> Scalars {
    var out: Scalars = []
    for scalar in text where scalar != out.last { out.append(scalar) }
    return out
  }

  static func sound(_ text: Scalars) -> Scalars {
    var out: Scalars = []
    for part in PythonText.words(plain(text)) {
      var word = Array(part)
      for start in starts where word.starts(with: start.from) {
        word = start.to + word.dropFirst(2)
      }
      for group in groups { word = word.replacing(group.from, with: group.to) }
      // A soft c and a soft g, before e, i and y.
      for index in word.indices.dropLast() where "eiy".unicodeScalars.contains(word[index + 1]) {
        if word[index] == "c" { word[index] = "s" }
        if word[index] == "g" { word[index] = "j" }
      }
      for single in singles { word = word.replacing(single.from, with: single.to) }
      if word.count > 3, word.last == "e" { word.removeLast() }
      out += withoutDoubles(word)
    }
    return out
  }

  /// The consonants of the sound, with near ones made equal.
  static func bones(_ text: Scalars) -> Scalars {
    let near = sound(text).flatMap { coarse[$0] ?? [$0] }
    return withoutDoubles(near.filter { !vowels.contains($0) })
  }

  private static func bigrams(_ text: Scalars) -> Set<UInt64> {
    let marked = ["#"] + text + ["#"]
    return Set(
      zip(marked, marked.dropFirst()).map { UInt64($0.value) << 32 | UInt64($1.value) })
  }

  // MARK: - The numbers

  /// 18 numbers from the letters and the sound. `before` is the text in front of the heard words.
  static func letterClues(before: Scalars, heard: Scalars, word: Scalars) -> [Double] {
    let a = plain(heard).filter { $0 != " " }
    let b = plain(word).filter { $0 != " " }
    let soundA = sound(heard)
    let soundB = sound(word)
    let bonesA = bones(heard)
    let bonesB = bones(word)
    let pairsA = bigrams(soundA)
    let pairsB = bigrams(soundB)
    let lastBefore = before.last { !PythonText.isSpace($0) }
    func flag(_ value: Bool) -> Double { value ? 1 : 0 }
    let clues: [Double] = [
      PythonText.ratio(soundA, soundB), flag(bonesA == bonesB), PythonText.ratio(bonesA, bonesB),
      PythonText.ratio(a, b),
      Double(pairsA.intersection(pairsB).count) / Double(max(1, pairsA.union(pairsB).count)),
      flag(a.prefix(1) == b.prefix(1)), flag(bonesA.prefix(1) == bonesB.prefix(1)),
      Double(min(a.count, 20)) / 20, Double(min(b.count, 20)) / 20,
      Double(min(PythonText.words(heard).count, 4)) / 4,
      Double(min(PythonText.words(word).count, 4)) / 4,
      flag(a == b), flag(heard.first?.properties.isUppercase == true),
      flag(word.first?.properties.isUppercase == true),
      flag(
        word.dropFirst().contains { $0.properties.isUppercase }
          || word.contains {
            $0.properties.numericType == .decimal || $0.properties.numericType == .digit
          }),
      flag(lastBefore.map { ".!?".unicodeScalars.contains($0) } ?? true),
      flag(!a.isEmpty && !b.isEmpty && (a.starts(with: b) || b.starts(with: a))),
      flag(a.suffix(1) == b.suffix(1)),
    ]
    return clues.map { PythonText.round($0, digits: 3) }
  }

  /// 5 numbers from how common the words are.
  static func wordClues(heard: Scalars, word: Scalars, table: WordTable) -> [Double] {
    func steps(_ text: Scalars) -> [Int] {
      // Python's `\w+`.
      let found = PythonText.lower(text)
        .split { !PythonText.isAlphanumeric($0) && $0 != "_" }
        .map { table.steps(of: String(String.UnicodeScalarView($0))) }
      return found.isEmpty ? [0] : found
    }
    let h = steps(heard)
    let w = steps(word)
    let lowest = h.min() ?? 0
    return [lowest, h.max() ?? 0, w.min() ?? 0, w.max() ?? 0].map { Double($0) / 16 }
      + [lowest >= 7 ? 1 : 0]
  }

  /// 6 numbers from the word pieces of the two lower case texts.
  static func pieceClues(heard: [Int], word: [Int], score: (Int) -> Double) -> [Double] {
    [heard, word].flatMap { ids -> [Double] in
      let found = ids.isEmpty ? [-20] : ids.map(score)
      return [
        max(found.reduce(0, +), -60) / -60, max(found.min() ?? -20, -20) / -20,
        Double(min(found.count, 8)) / 8,
      ]
    }.map { PythonText.round($0, digits: 4) }
  }
}
