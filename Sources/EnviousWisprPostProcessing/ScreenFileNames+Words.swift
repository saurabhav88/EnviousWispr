import Foundation

/// The words of a text, the file names in it, and the places where a file ending was said (#5556 part 3).
extension ScreenFileNames {
  struct Word {
    /// Without the marks around it. A dot in front stays: ".go".
    let text: String
    let core: Range<String.Index>
    let parts: [String]
    /// A mark follows: a spoken name does not run across it.
    var endsPhrase = false

    var isDeterminer: Bool { ScreenFileNames.determiners.contains(text.lowercased()) }
    /// "In", "because": what the words before it describe is over.
    var startsPlace: Bool { ScreenFileNames.connectors.contains(text.lowercased()) }
  }

  static func words(_ text: String) -> [Word] {
    var words: [Word] = []
    var end = text.startIndex
    for piece in text.split(whereSeparator: \.isWhitespace) {
      if !words.isEmpty, text[end..<piece.startIndex].contains(where: \.isNewline) {
        words[words.count - 1].endsPhrase = true
      }
      end = piece.endIndex
      guard var start = piece.firstIndex(where: isWordCharacter),
        let last = piece.lastIndex(where: isWordCharacter)
      else {
        // A dash between two words.
        if !words.isEmpty { words[words.count - 1].endsPhrase = true }
        continue
      }
      if start > piece.startIndex, piece[piece.index(before: start)] == "." {
        start = piece.index(before: start)
      }
      let core = start..<piece.index(after: last)
      let word = String(piece[core])
      words.append(
        Word(
          text: word, core: core, parts: parts(word), endsPhrase: core.upperBound < piece.endIndex))
    }
    return words
  }

  private static func isWordCharacter(_ c: Character) -> Bool {
    c.isLetter || c.isNumber || c == "_"
  }

  // MARK: - Names on screen

  /// Each file name of one line of the window.
  static func names(in line: String) -> [String] {
    let words = words(line)
    var names: [String] = []
    var phrase = 0
    for (i, word) in words.enumerated() {
      let isLast = i == words.count - 1
      defer { if word.endsPhrase { phrase = i + 1 } }
      guard word.text.contains(".") else { continue }
      for run in word.text.split(whereSeparator: { !isWordCharacter($0) && !"-.+@~#".contains($0) })
      {
        let name = String(run.drop { !isWordCharacter($0) })
        // An ending nobody knows counts only when the name stands alone, as in a list of files.
        if isFile(name, orRare: words.count == 1 && name == word.text) { names.append(name) }
      }
      // A name with spaces is known only when nothing else stands around it.
      guard isLast || word.endsPhrase, isFile(word.text) else { continue }
      for first in Set([isLast ? 0 : phrase, phrase]) where first < i && i - first < 8 {
        let name = String(line[words[first].core.lowerBound..<word.core.upperBound])
        if name.allSatisfy(isOrdinary),
          name.count(where: { $0 == "(" }) == name.count(where: { $0 == ")" }),
          name.count(where: { $0 == "[" }) == name.count(where: { $0 == "]" })
        {
          names.append(name)
        }
      }
    }
    return names
  }

  /// Whether an ordinary file name has this character. A coding app shows files from other people beside
  /// its terminal, and there a mark such as "*", ";" or "$" runs or replaces something. Nobody says those
  /// marks, so a name with one stays as it was spoken. Only the marks of a plain keyboard can do that: the
  /// name of a macOS screenshot has a special space in it.
  ///
  /// It looks at each part of the character: ";" with an accent on it is one character, and still a ";".
  private static func isOrdinary(_ c: Character) -> Bool {
    c.unicodeScalars.allSatisfy { part in
      guard part.isASCII else { return part.properties.generalCategory != .control }
      return isWordCharacter(Character(part)) || " -.,+@#%&'()[]".unicodeScalars.contains(part)
    }
  }

  private static func isFile(_ name: String, orRare: Bool = false) -> Bool {
    guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return false }
    let ending = name[name.index(after: dot)...].lowercased()
    return ScreenFileEndings.known.contains(ending)
      || orRare && (2...6).contains(ending.count) && ending.allSatisfy { $0.isASCII && $0.isLetter }
        && !ScreenFileEndings.web.contains(ending)
        && name.contains { "_-".contains($0) || $0.isNumber }
  }

  // MARK: - Spoken endings

  struct Ending {
    /// "dot swift" or ".swift". Else only the ending was said: "package json".
    let isMarked: Bool
    /// The first word that is not wholly part of the name before the ending.
    let stemEnd: Int
    /// What the word at `stemEnd` holds of the name: "Run" of "Run.png".
    var stemTail: [String] = []
    let readings: [Reading]

    struct Reading {
      let said: String
      /// The last word of the ending.
      let last: Int
    }

    /// What was said before the ending, up to the nearest mark or `free`, with the word of each part.
    func stem(in words: [Word], from free: Int) -> [(text: String, word: Int)] {
      var first = stemEnd
      while first > free, stemEnd - first < 9, !words[first - 1].endsPhrase { first -= 1 }
      return ScreenFileNames.spoken(
        (first..<stemEnd).flatMap { i in words[i].parts.map { ($0, i) } }
          + stemTail.map { ($0, stemEnd) })
    }
  }

  static func endings(in words: [Word]) -> [Ending] {
    /// `begin` and up to `most` words from `i` on, each number of words as one reading.
    func readings(_ begin: String = "", from i: Int, most: Int) -> [Ending.Reading] {
      var said = parts(begin)
      var out = begin.isEmpty ? [] : [Ending.Reading(said: joined(said), last: i - 1)]
      for next in i..<max(i, min(words.count, i + most)) {
        if words[next - 1].endsPhrase { break }
        said += words[next].parts
        out.append(Ending.Reading(said: joined(said), last: next))
      }
      return out
    }
    var out: [Ending] = []
    for (i, word) in words.enumerated() {
      let text = word.text
      for dot in text.indices where text[dot] == "." && (i > 0 || dot > text.startIndex) {
        let tail = String(text[text.index(after: dot)...])
        guard tail.first.map({ $0.isLetter || $0.isNumber }) == true else { continue }
        out.append(
          Ending(
            isMarked: true, stemEnd: i, stemTail: parts(String(text[..<dot])),
            readings: readings(tail, from: i + 1, most: 2)))
      }
      guard i > 0 else { continue }
      if text.lowercased() == "dot" {
        out.append(Ending(isMarked: true, stemEnd: i, readings: readings(from: i + 1, most: 5)))
      } else if !words[i - 1].endsPhrase {
        out.append(Ending(isMarked: false, stemEnd: i, readings: readings(from: i, most: 4)))
      }
    }
    return out
  }

  fileprivate static let determiners: Set<String> = [
    "a", "an", "the", "this", "that", "my", "your", "our", "his", "her", "their", "every", "each",
    "any", "some", "which", "what", "whose", "no", "all", "both",
  ]
  fileprivate static let connectors: Set<String> = [
    "in", "into", "inside", "on", "to", "from", "of", "for", "with", "without", "at", "by", "via",
    "about", "like", "than", "then", "because", "if", "when", "while", "where", "is", "are", "not",
  ]

  // MARK: - Parts of a name

  /// Lower case parts: split at case changes, numbers and marks.
  static func parts(_ text: String) -> [String] {
    var out: [String] = []
    var current = ""
    let letters = Array(text)
    for (i, letter) in letters.enumerated() {
      guard letter.isLetter || letter.isNumber else {
        if !current.isEmpty { out.append(current) }
        // "P&L" is said as `PnL`.
        if letter == "&" { out.append("n") }
        current = ""
        continue
      }
      if let last = current.last {
        let isLowerNext = i + 1 < letters.count && letters[i + 1].isLowercase
        if last.isNumber != letter.isNumber
          || letter.isUppercase && (last.isLowercase || last.isUppercase && isLowerNext)
        {
          out.append(current)
          current = ""
        }
      }
      current.append(letter)
    }
    if !current.isEmpty { out.append(current) }
    return out.map { $0.lowercased() }
  }

  private static func joined(_ parts: [String]) -> String {
    spoken(parts.map { ($0, 0) }).map(\.text).joined()
  }

  /// The parts as somebody says them: numbers as digits, without the words that only name a mark.
  /// "episode oh four" and `episode-004` are the same, and so are "twenty twenty six" and `2026`.
  static func spoken(_ parts: [(text: String, word: Int)]) -> [(text: String, word: Int)] {
    var out: [(text: String, word: Int)] = []
    var digits = ""
    var start = 0
    func close() {
      guard !digits.isEmpty else { return }
      let short = digits.drop { $0 == "0" }
      out.append((short.isEmpty ? "0" : String(short), start))
      digits = ""
    }
    var i = 0
    while i < parts.count {
      let (part, word) = parts[i]
      let next = i + 1 < parts.count ? parts[i + 1].text : ""
      i += 1
      if digits.isEmpty { start = word }
      if part.first?.isNumber == true {
        digits += part
      } else if part == "oh", units[next] != nil || next.first?.isNumber == true {
        digits += "0"
      } else if let ten = tens[part] {
        let unit = units[next].flatMap { (1...9).contains($0) ? $0 : nil }
        digits += String(ten + (unit ?? 0))
        if unit != nil { i += 1 }
      } else if let unit = units[part] {
        digits += String(unit)
      } else if !marks.contains(part) {
        close()
        out.append((part == "version" ? "v" : part, word))
      }
    }
    close()
    return out
  }

  private static let marks: Set<String> = ["dash", "hyphen", "underscore", "dot"]
  private static let units = numbered(
    """
    zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen
    seventeen eighteen nineteen
    """
  ) { $0 }
  private static let tens = numbered("twenty thirty forty fifty sixty seventy eighty ninety") {
    ($0 + 2) * 10
  }

  private static func numbered(_ words: String, _ value: (Int) -> Int) -> [String: Int] {
    Dictionary(
      uniqueKeysWithValues: words.split(whereSeparator: \.isWhitespace).enumerated().map {
        (String($1), value($0))
      })
  }
}
