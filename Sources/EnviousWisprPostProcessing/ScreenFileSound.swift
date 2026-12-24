import Foundation

/// How alike two written words sound in English, roughly, for spellings that a speech engine guessed
/// (#5556 part 3): "kwibble ton" and `quibbleton`, "frozedates" and `frost-dates`.
enum ScreenFileSound {
  /// 1 for the same sounds, 0 for nothing in common. A number has no other spelling: it is equal or it is not.
  ///
  /// - Parameter anyStart: true for the letters of a file ending, which are said without a pause.
  static func likeness(_ a: String, _ b: String, anyStart: Bool = false) -> Double {
    let (a, b) = (sounds(a), sounds(b))
    guard !a.isEmpty, !b.isEmpty, anyStart || change(consonant(a), consonant(b)) <= 0.5 else {
      return 0
    }
    var row = [0.0]
    for sound in b { row.append(row[row.count - 1] + missing(sound)) }
    for x in a {
      var next = [row[0] + missing(x)]
      for (j, y) in b.enumerated() {
        next.append(min(row[j] + change(x, y), row[j + 1] + missing(x), next[j] + missing(y)))
      }
      row = next
    }
    return max(0, 1 - row[b.count] / Double(max(a.count, b.count)))
  }

  /// The first consonant when it is one of the first two sounds. A speech engine misses the end or the middle
  /// of a word, almost never this one.
  private static func consonant(_ sounds: [Character]) -> Character {
    sounds.prefix(2).first { !vowels.contains($0) && $0 != "h" } ?? sounds[0]
  }

  /// One sign for one sound: `S` is sh or ch, `k` is also a hard c and q.
  static func sounds(_ word: String) -> [Character] {
    let letters = Array(
      word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))
    var out: [Character] = []
    var i = 0
    while i < letters.count {
      var signs: [Character] = []
      var length = 0
      for size in [3, 2] where length == 0 && i + size <= letters.count {
        if let found = groups[String(letters[i..<i + size])] { (signs, length) = (found, size) }
      }
      if length == 0 {
        length = 1
        switch letters[i] {
        case "c": signs = [i + 1 < letters.count && "eiy".contains(letters[i + 1]) ? "s" : "k"]
        case "q": signs = ["k"]
        case "z": signs = ["s"]
        case "y": signs = ["i"]
        case "x": signs = i == 0 ? ["s"] : ["k", "s"]
        default: signs = [letters[i]]
        }
      }
      // A letter that is written twice is one sound. A number is not.
      for sign in signs where out.last != sign || sign.isNumber { out.append(sign) }
      i += length
    }
    if out.count > 2, out.last == "e" { out.removeLast() }
    return out
  }

  private static let groups: [String: [Character]] = [
    "tch": ["S"], "sch": ["S"], "sh": ["S"], "ch": ["S"], "ph": ["f"], "ck": ["k"], "wh": ["w"],
    "wr": ["r"],
    "kn": ["n"], "gh": [], "th": ["t"], "dg": ["j"], "qu": ["k", "w"], "ee": ["i"], "ea": ["i"],
    "oo": ["u"],
    "ou": ["u"], "ow": ["o"],
  ]

  private static let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
  private static let near: Set<Set<Character>> = [
    ["b", "p"], ["d", "t"], ["g", "k"], ["f", "v"], ["m", "n"], ["s", "S"], ["j", "S"], ["g", "j"],
    ["v", "w"],
  ]

  private static func missing(_ sound: Character) -> Double {
    if sound.isNumber { return 100 }
    // Many people do not say an r at the end of a syllable.
    return vowels.contains(sound) || sound == "h" || sound == "r" ? 0.5 : 1
  }

  private static func change(_ a: Character, _ b: Character) -> Double {
    if a == b { return 0 }
    if a.isNumber || b.isNumber { return 100 }
    if vowels.contains(a), vowels.contains(b) { return 0.3 }
    return near.contains([a, b]) ? 0.5 : 1
  }
}
